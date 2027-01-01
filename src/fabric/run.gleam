//// What a run is and what it can become. These are plain data: a suspended
//// run is exactly its stored `Snapshot`, with no process behind it.

import fabric/budget
import fabric/internal/ids
import fabric/internal/run_id
import fabric/media.{type Media}
import fabric/model.{type Message, type ModelError, type ToolCall}
import fabric/reviewer.{type Reviewer}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/calendar
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}

/// The id of a run. The caller chooses it when it starts a run
/// (`fabric.start`, `graph.start`): `new_id()` for a fresh one, or
/// `parse_id` of an application key (a job id, an order id) so that a
/// retried start finds the run it already started. A string from outside (a
/// link, a form, a job payload) becomes one only through `parse_id`.
pub type RunId =
  run_id.RunId

/// A bound on a wait. `Infinity` is never a default: a caller that wants
/// a wait unbounded says so.
pub type Timeout {
  After(Duration)
  Infinity
}

/// A fresh run id: `run-` and 32 random lowercase hexadecimal characters
/// (128 random bits), so fresh ids do not collide.
pub fn new_id() -> RunId {
  run_id.from_string("run-" <> ids.random())
}

/// A run id in the shape Fabric issues: 1 to 128 letters, digits, `-` and
/// `_`. Anything else names no run. A well-formed id may still name no
/// stored run; commands then report `RunNotFound`.
pub fn parse_id(text: String) -> Result(RunId, Nil) {
  let length = string.length(text)
  let allowed =
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"
  case
    length >= 1
    && length <= 128
    && list.all(string.to_graphemes(text), string.contains(allowed, _))
  {
    True -> Ok(run_id.from_string(text))
    False -> Error(Nil)
  }
}

/// A run id derived from an application key, for a start that must be
/// idempotent: the same parts always give the same id, so a start retried
/// with them finds its run (`AlreadyStarted`). Unlike `parse_id` it is total.
///
/// `prefix` names the kind of work, is written in source code, and must be 1
/// to 32 ASCII letters and digits; any other prefix is a bug and panics.
/// The parts are joined to it with `-`: `id_from_parts("job", ["42", "1"])`
/// is `job-42-1`. When that text is not a valid id (a part has other
/// characters, or it is longer than 128 characters), the id is the prefix,
/// `_` and the SHA-256 of the parts in hexadecimal instead, which stays
/// unique and stable.
///
/// The join does not keep parts apart: `["4-2"]` and `["4", "2"]` give the
/// same text, and so do `["x", "1"]` and `["x-1"]`. Two rules keep the ids
/// of one prefix from colliding:
///
/// - One prefix names one shape: the same number of parts, of the same
///   kinds, every time. A second shape, such as a retry beside a first
///   attempt, gets a prefix of its own.
/// - Parts that cannot contain `-` or have a fixed length (digits, a uuid)
///   come first. At most one part is free text, and it comes last.
///
/// When a retry must start a fresh run rather than find the old one, give
/// retries their own prefix and put the attempt before the key:
/// `id_from_parts("jobretry", ["1", key])`. Adding the attempt after a
/// free-text key under the first attempt's prefix collides: key `x` at
/// attempt 1 and key `x-1` at its first attempt are both `job-x-1`.
///
/// Child runs that delegations start are named by Fabric, not by
/// `id_from_parts`: from record version 9 by a hash prefixed `agent-`, and
/// with an older record writer by the parent id, `-` and a sequence number,
/// which an application id such as `job-42-1` can also take. Either way a
/// run stored under such an id is a child only when its record names the
/// delegation as its parent; any other run there is never adopted,
/// cancelled or reached through the parent.
pub fn id_from_parts(prefix: String, parts: List(String)) -> RunId {
  let letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
  let length = string.length(prefix)
  case
    length >= 1
    && length <= 32
    && list.all(string.to_graphemes(prefix), string.contains(letters, _))
  {
    False ->
      panic as {
        "run.id_from_parts: the prefix must be 1 to 32 ASCII letters and digits: "
        <> string.inspect(prefix)
      }
    True -> {
      let text = string.join([prefix, ..parts], "-")
      case parse_id(text) {
        Ok(id) -> id
        Error(Nil) ->
          run_id.from_string(
            prefix <> "_" <> ids.sha256_hex(string.join(parts, "\u{0}")),
          )
      }
    }
  }
}

pub fn id_to_string(id: RunId) -> String {
  run_id.to_string(id)
}

/// Identifies an action within one run. A provider call id alone is not
/// unique: providers reuse ids on later turns.
pub type ActionId {
  ActionId(turn: Int, call_id: String)
}

/// Names one action of one run: the delegation that started a sub-agent
/// run, or an uncertain effect to reconcile.
pub type ActionRef {
  ActionRef(run: RunId, id: ActionId)
}

/// The standard text form of an action id: its turn in decimal, `.`, and
/// its call id as the provider sent it, such as `2.call_7`. A key for an
/// application's own records (an occurrence, an idempotency row).
/// `parse_action_id` reads it back: the turn has no `.`, so the first `.`
/// separates, and a call id may itself contain `.` or `/`.
pub fn action_id_to_string(id: ActionId) -> String {
  int.to_string(id.turn) <> "." <> id.call_id
}

/// Reads `action_id_to_string`'s form back. Anything else, including a
/// turn not written as `int.to_string` writes it (`+2`, `02`), is
/// `Error(Nil)`. For every action id,
/// `parse_action_id(action_id_to_string(id)) == Ok(id)`.
pub fn parse_action_id(text: String) -> Result(ActionId, Nil) {
  use #(turn_text, call_id) <- result.try(string.split_once(text, "."))
  use turn <- result.try(int.parse(turn_text))
  case int.to_string(turn) == turn_text {
    True -> Ok(ActionId(turn, call_id))
    False -> Error(Nil)
  }
}

/// The standard text form of an action reference: its run id, `/`, and its
/// action id's text form (`action_id_to_string`), such as
/// `run-1f2e/2.call_7`. A run id never contains `/`, so the first `/`
/// separates. `parse_action_ref` reads it back.
pub fn action_ref_to_string(reference: ActionRef) -> String {
  id_to_string(reference.run) <> "/" <> action_id_to_string(reference.id)
}

/// Reads `action_ref_to_string`'s form back; the run id must be one
/// `parse_id` accepts. For every reference whose run id has the shape
/// Fabric issues, `parse_action_ref(action_ref_to_string(r)) == Ok(r)`.
pub fn parse_action_ref(text: String) -> Result(ActionRef, Nil) {
  use #(run_text, action_text) <- result.try(string.split_once(text, "/"))
  use run <- result.try(parse_id(run_text))
  use id <- result.try(parse_action_id(action_text))
  Ok(ActionRef(run, id))
}

/// The durable attachment that owns a run. Graph visits and chat actions
/// have different identities; neither is encoded as the other.
pub type Parent {
  AgentParent(run: RunId, id: ActionId)
  GraphParent(run: RunId, activation: Int)
  GraphBranch(run: RunId, activation: Int, member: Int)
}

/// Which approval an action needs. `version` lets an application change the
/// requirement for an action and have stale approvals refused.
pub type Requirement {
  Requirement(name: String, version: Int)
}

/// A run's status. `answer` is the agent's answer type
/// (`agent.with_answer`): `String` for a plain agent, and for commands that
/// read the store without an agent (`fabric.cancel_stored`).
pub type Status(answer) {
  /// A model call or a tool is in flight, driven by a runner.
  Working
  /// Work is in flight but no runner known to this store drives it: its
  /// runner was lost, or the run is driven through another `Store`.
  /// `fabric.recover` takes it over; a sub-agent run is recovered through
  /// its root (`fabric.SubAgentRun`). On an unleased store the previous
  /// owner must be known to be gone; a leased store checks ownership.
  /// A configured sweeper recovers it after the lease expires.
  Unattended
  /// Nothing is in flight and the run cannot continue without outside
  /// input: approvals to answer or uncertain effects to reconcile.
  Suspended(approvals: List(PendingApproval), uncertain: List(UncertainAction))
  Finished(Outcome(answer))
}

/// Identifies one approval request. `revision` is unique within the run and
/// survives restarts, so a reference stays answerable until it is answered,
/// superseded by a new requirement, or voided by the run ending. References are
/// plain data: an application may serialize one (into a link or a form) and
/// rebuild it later; `fabric.approve` and `fabric.reject` check it against the
/// stored record.
pub type ApprovalRef {
  ApprovalRef(run: RunId, id: ActionId, requirement: Requirement, revision: Int)
}

/// An approval request waiting for an answer. Read it by label: Fabric may
/// add fields. `expires` is when it expires unanswered (`None`: never); an
/// expired request rejects its action (see `agent.with_approval_expiry`).
pub type PendingApproval {
  PendingApproval(
    reference: ApprovalRef,
    tool: String,
    arguments_json: String,
    expires: Option(Timestamp),
  )
}

/// The answer to an approval request.
pub type Answer {
  Approve
  /// The action does not run; the model sees `reason`.
  Reject(reason: String)
  /// No one answered before the request's deadline: the action does not
  /// run, and the model sees that its approval expired.
  Expired
}

/// An answered approval request, kept on its action. Read it by label:
/// Fabric may add fields.
///
/// `reviewer` is the identity the approvers' `verify` returned for the
/// proof the answer was given with (`fabric/approvers`), and `verifier`
/// those approvers' name. Both are `None` for an `Expired` answer. An
/// answer stored before reviewers were required has neither, and one
/// stored before proofs were required has a reviewer the application
/// named, with no verifier.
pub type Approval {
  Approval(
    requirement: Requirement,
    revision: Int,
    answer: Answer,
    reviewer: Option(Reviewer),
    verifier: Option(String),
  )
}

/// The agent definition a run was started with. A stored run continues
/// only under the same name and version.
pub type DefinitionId {
  DefinitionId(name: String, version: Int)
}

/// Why a stored run cannot continue under a given agent.
pub type Incompatibility {
  /// The run was started by another agent definition.
  OtherAgent(stored: DefinitionId)
  /// An action that may still run names a tool the agent does not have.
  ToolNotRegistered(id: ActionId, tool: String)
  /// An action that has not started yet names a tool whose input codec no
  /// longer accepts its arguments.
  ArgumentsNotAccepted(id: ActionId, tool: String, detail: String)
}

/// An effect of unknown status. `reference` names its run (this run, or one
/// of its sub-agent runs) and action; `fabric.reconcile` takes it.
pub type UncertainAction {
  UncertainAction(reference: ActionRef, tool: String, evidence: String)
}

/// How a run ended. This union may grow: keep a catch-all.
pub type Outcome(answer) {
  /// The model's final answer, read with the agent's answer codec
  /// (`agent.with_answer`), or its text for a plain agent.
  /// Completion does not mean that every action succeeded: denied or failed
  /// tools can be observations the model answered. Read `fabric.snapshot(handle)`
  /// and inspect the returned snapshot's `actions` and the application's effect record.
  Completed(answer: answer)
  /// The model's final answer is not one the agent's codec reads: `raw` is
  /// the text it sent last, `reason` the codec's complaint. A run ends this
  /// way when the model answers so on its last answer attempt
  /// (`agent.with_answer_attempts`) or with no turn or token left for a
  /// correction; a stored run reads this way when the agent
  /// that reads it has another codec than the one it completed under (a run
  /// stored before `with_answer`, say). Its effects have happened.
  AnswerInvalid(raw: String, reason: String)
  Refused(reason: String)
  OutputLimited(partial_text: String)
  /// A limit was reached. Outstanding tool calls are kept as `NotStarted`.
  BudgetExhausted(Budget)
  /// A token budget is set but the provider did not report usage for the
  /// reply of this turn, so the budget cannot be enforced.
  BudgetUnverifiable(turn: Int)
  Cancelled
  Failed(HostFailure)
  /// The policy handed the action `action` over to another system
  /// (`policy.HandOver`): the run ended there, with no further model turn
  /// and without running the action's tool. `tool` and `arguments_json` are
  /// the call as the model sent it and the record keeps it; `reason` is the
  /// policy's. `action` names this run's action, or for a sub-agent's
  /// handover the child run's action, which ended its delegating parent
  /// too. The run has no answer: the application continues the work from
  /// these fields, keyed by `action`.
  HandedOver(
    action: ActionRef,
    tool: String,
    arguments_json: String,
    reason: String,
  )
}

/// One line for logs and for a caller that reports why a run did not
/// complete, such as an MCP tool that served the run.
pub fn describe_outcome(outcome: Outcome(answer)) -> String {
  case outcome {
    Completed(_) -> "the run completed"
    AnswerInvalid(reason:, ..) ->
      "the model's final answer is invalid: " <> reason
    Refused(reason) -> "the model refused: " <> reason
    OutputLimited(_) -> "the model's reply reached its output limit"
    BudgetExhausted(TurnLimit(limit)) ->
      "the run used all of its " <> int.to_string(limit) <> " model attempts"
    BudgetExhausted(TokenLimit(limit, used)) ->
      "the run used "
      <> int.to_string(used)
      <> " tokens of its budget of "
      <> int.to_string(limit)
    BudgetExhausted(FamilyLimit(_)) -> "the run family's shared budget is spent"
    BudgetUnverifiable(turn) ->
      "the provider reported no token usage for model attempt "
      <> int.to_string(turn)
      <> ", so the token budget cannot be enforced"
    Cancelled -> "the run was cancelled"
    Failed(failure) -> describe_host_failure(failure)
    HandedOver(tool:, reason:, ..) ->
      "the run handed its call of " <> tool <> " over: " <> reason
  }
}

/// The run-wide budget that ended a run.
pub type Budget {
  TurnLimit(limit: Int)
  TokenLimit(limit: Int, used: Int)
  /// Shared by the root and all managed descendants.
  FamilyLimit(budget.Denial)
}

/// The sub-agent limit that refused one delegation; the run continues.
pub type DelegationLimit {
  /// A run starts at most `limit` sub-agent runs.
  ChildLimit(limit: Int)
  /// Sub-agents nest at most `limit` levels below the root run.
  DepthLimit(limit: Int)
}

/// Failures of the host rather than of the model or a tool's business logic.
/// This union may grow: keep a catch-all, or branch on `host_failure_kind`.
pub type HostFailure {
  PolicyFailed(id: ActionId, reason: String)
  OutputEncodingFailed(id: ActionId, detail: String)
  /// The call's arguments were admitted, but when its tool started they no
  /// longer decode, or no tool of that name is registered: the tool changed
  /// between admission and start. The handler did not run. It is not shown
  /// to the model, whose arguments were valid.
  ToolChanged(id: ActionId, detail: String)
  ModelFailed(ModelError)
  ModelProtocolViolation(reason: String)
}

/// A stable classification of `HostFailure`, by the part of the host to
/// look at. It never gains variants.
pub type HostFailureKind {
  /// The policy failed on an action (`PolicyFailed`).
  PolicyFault
  /// A tool's result could not be recorded, or the tool changed between
  /// admission and start (`OutputEncodingFailed`, `ToolChanged`).
  ToolFault
  /// The model call failed after its retries, or the model broke the
  /// protocol (`ModelFailed`, `ModelProtocolViolation`). A `ModelFailed`
  /// carries its own `model.error_kind`.
  ModelFault
}

pub fn host_failure_kind(failure: HostFailure) -> HostFailureKind {
  case failure {
    PolicyFailed(..) -> PolicyFault
    OutputEncodingFailed(..) | ToolChanged(..) -> ToolFault
    ModelFailed(_) | ModelProtocolViolation(_) -> ModelFault
  }
}

/// One line for logs; `describe_outcome` uses it for `Failed`.
pub fn describe_host_failure(failure: HostFailure) -> String {
  case failure {
    PolicyFailed(reason:, ..) -> "the policy failed: " <> reason
    OutputEncodingFailed(detail:, ..) ->
      "a tool's result could not be recorded: " <> detail
    ToolChanged(detail:, ..) ->
      "a tool changed after its call was admitted: " <> detail
    ModelFailed(error) -> "the model failed: " <> model.describe_error(error)
    ModelProtocolViolation(reason) -> "the model broke the protocol: " <> reason
  }
}

/// Where one action stands. This union may grow: keep a catch-all, or
/// branch on `action_state_kind`.
pub type ActionState {
  /// Allowed and waiting for a concurrency slot. A read (`tool.read`) with
  /// an identical read of its batch that runs, or is queued before it,
  /// waits for that read's result instead.
  Queued
  /// The start was committed before the tool body ran.
  Running
  /// Waiting for an answer to its approval request. `expires` is the
  /// request's deadline (`agent.with_approval_expiry`): after it the
  /// request expires, and the action is rejected. `None` never expires.
  AwaitingApproval(
    requirement: Requirement,
    revision: Int,
    expires: Option(Timestamp),
  )
  /// The tool's encoded output, and the media it returned beside it
  /// (`tool.bind_with_media`).
  Succeeded(content: String, media: List(Media))
  /// A typed failure; `content` is what the model sees.
  ToolFailed(content: String)
  Denied(reason: String)
  /// A reviewer rejected the action; the model sees `reason`.
  Rejected(reason: String)
  InvalidArguments(detail: String)
  UnknownTool
  /// The effect may or may not have happened; the next model turn waits for
  /// reconciliation.
  Uncertain(evidence: String)
  Reconciled(content: String)
  /// A finished parent's uncertain delegation was settled from the child's
  /// saved outcome. This is evidence only, never a model-visible tool result.
  /// Its answer is the child's stored text.
  ChildSettled(outcome: Outcome(String))
  /// Withdrawn before it started (cancellation, a budget, or a host failure).
  NotStarted
  /// A sub-agent run (`ActionRecord.child`) is working on it; its outcome
  /// becomes this action's result.
  Delegated
  /// A delegation refused before the policy because it would exceed a
  /// sub-agent limit; the model sees why.
  LimitReached(DelegationLimit)
  /// The host could not complete the action: its output could not be
  /// encoded, or its tool changed after admission. The run stopped.
  Faulted(detail: String)
  /// The policy handed the action over to another system
  /// (`policy.HandOver`), with `reason`: its tool never ran, the model never
  /// sees a result for it, and the run ended `HandedOver`. A delegation
  /// whose sub-agent run handed one of its own actions over is in this
  /// state too.
  Handover(reason: String)
}

/// A stable classification of `ActionState`, by what the caller does next.
/// It never gains variants.
pub type ActionStateKind {
  /// The action settles without the caller (`Queued`, `Running`,
  /// `Delegated`). A delegation's sub-agent run may itself wait for input.
  Active
  /// The action waits for an answer to its approval request
  /// (`AwaitingApproval`): `fabric.approve` or `fabric.reject` it.
  NeedsApproval
  /// The action's effect is of unknown status (`Uncertain`):
  /// `fabric.reconcile` it.
  NeedsReconciliation
  /// The action has its final state: a result the model sees or saw, a
  /// refusal, a settlement, a withdrawal, a host fault or a handover.
  Ended
}

pub fn action_state_kind(state: ActionState) -> ActionStateKind {
  case state {
    Queued | Running | Delegated -> Active
    AwaitingApproval(..) -> NeedsApproval
    Uncertain(_) -> NeedsReconciliation
    Succeeded(..)
    | ToolFailed(_)
    | Denied(_)
    | Rejected(_)
    | InvalidArguments(_)
    | UnknownTool
    | Reconciled(_)
    | ChildSettled(_)
    | NotStarted
    | LimitReached(_)
    | Faulted(_)
    | Handover(_) -> Ended
  }
}

/// One line for logs. It names a tool's result (`Succeeded`, `ToolFailed`,
/// `Reconciled`) and a sub-agent's answer only by their presence: they may
/// carry application data.
pub fn describe_action_state(state: ActionState) -> String {
  case state {
    Queued -> "queued for a concurrency slot"
    Running -> "running"
    AwaitingApproval(requirement:, revision:, expires:) ->
      "awaiting approval ("
      <> requirement.name
      <> " version "
      <> int.to_string(requirement.version)
      <> ", revision "
      <> int.to_string(revision)
      <> ")"
      <> case expires {
        option.Some(at) ->
          ", expires at " <> timestamp.to_rfc3339(at, calendar.utc_offset)
        option.None -> ""
      }
    Succeeded(..) -> "succeeded"
    ToolFailed(_) -> "the tool failed; the model sees its failure"
    Denied(reason) -> "denied by the policy: " <> reason
    Rejected(reason) -> "rejected by a reviewer: " <> reason
    InvalidArguments(detail) -> "its arguments are invalid: " <> detail
    UnknownTool -> "no tool of that name"
    Uncertain(evidence) -> "its effect is uncertain: " <> evidence
    Reconciled(_) -> "reconciled"
    ChildSettled(outcome) ->
      "settled from its sub-agent run: " <> describe_outcome(outcome)
    NotStarted -> "withdrawn before it started"
    Delegated -> "delegated to a sub-agent run"
    LimitReached(ChildLimit(limit)) ->
      "refused: a run starts at most "
      <> int.to_string(limit)
      <> " sub-agent runs"
    LimitReached(DepthLimit(limit)) ->
      "refused: sub-agents nest at most "
      <> int.to_string(limit)
      <> " levels below the root run"
    Faulted(detail) -> "the host could not complete it: " <> detail
    Handover(reason) -> "handed over to another system: " <> reason
  }
}

/// One action of a run. Read it by label: Fabric may add fields.
/// `approvals` lists the answered approval requests of the action, oldest
/// first. `child` names the sub-agent run a delegation started, from the
/// moment it is started, and stays after the action settles. `replays`
/// counts how often a replayable tool's body was started again after a
/// crash, a timeout or a lost runner (`tool.with_replay`).
///
/// `recalled_from` names the action of the same run whose body produced
/// this action's result, for a call of a read tool (`tool.read`) whose body
/// did not run: it repeated a read that had succeeded, or it was an
/// identical read of the same model turn that took the result of the one
/// that ran, success or typed failure. Only a `Succeeded` or `ToolFailed`
/// action carries it; every other action has `None`. A record written
/// before Fabric 0.8 reads as `None`.
///
/// `caller` names the action whose tool body made this call: a read called
/// from code (`tool.call_reads`), such as from the Lua of `fabric_sandbox`,
/// is a nested action of the batch, with an id that extends its caller's
/// (`c1/1`, `c1/2`, ...). Its result goes back to its caller, never to the
/// model. `None` for a call the model made, and in a record written before
/// version 11.
pub type ActionRecord {
  ActionRecord(
    id: ActionId,
    call: ToolCall,
    state: ActionState,
    approvals: List(Approval),
    child: Option(RunId),
    replays: Int,
    recalled_from: Option(ActionId),
    caller: Option(ActionId),
  )
}

/// Token totals over every reply and every failed model call that reported
/// tokens. They are what the providers reported: a call that failed before its
/// last report may have cost more. `unreported_replies` counts replies that
/// arrived without usage; they are not counted as zero. `input_tokens`
/// includes cached input and `output_tokens` includes thoughts.
/// `thought_tokens`, `cache_read_tokens` and `cache_write_tokens` sum the
/// counts the replies reported, each `None` while no reply has reported one.
pub type TokenUsage {
  TokenUsage(
    input_tokens: Int,
    output_tokens: Int,
    unreported_replies: Int,
    thought_tokens: Option(Int),
    cache_read_tokens: Option(Int),
    cache_write_tokens: Option(Int),
  )
}

/// No tokens: the totals of a run before its first reply.
pub fn no_tokens() -> TokenUsage {
  TokenUsage(0, 0, 0, None, None, None)
}

/// One model call of a run: the model attempt `turn` (the `turn` of the
/// actions it requested, `ActionId.turn`), the tokens the provider reported,
/// and how long the call took. Read it by label: Fabric may add fields.
///
/// `duration` is measured by the runner's node, on its monotonic clock,
/// in whole milliseconds, from the start of the model call to its result.
/// It excludes the wait before a retry and Fabric's own checks before the
/// call.
pub type ModelCall {
  /// The model replied and Fabric applied the reply. `usage` is `None` when
  /// the provider reported none; it is never zero for that reason.
  CallReplied(turn: Int, usage: Option(model.Usage), duration: Duration)
  /// The call gave no usable reply, and the provider had reported tokens
  /// before it failed.
  CallFailed(turn: Int, usage: model.Usage, duration: Duration)
}

/// The tokens the provider reported for `call`, however the call ended.
pub fn call_usage(call: ModelCall) -> Option(model.Usage) {
  case call {
    CallReplied(usage:, ..) -> usage
    CallFailed(usage:, ..) -> Some(usage)
  }
}

/// The model calls a run record keeps, oldest first: one for each attempt
/// whose reply was applied, and one for each attempt that failed after the
/// provider had reported tokens. An attempt that failed without a report,
/// was cancelled or was lost with its runner has none, so `turns_used` and
/// not the length of the list is the number of attempts. A consumer that
/// needs all of them matches `AllKept`.
pub type ModelCalls {
  /// The record kept every such call. Their usage adds up to the run's
  /// `TokenUsage`.
  AllKept(calls: List(ModelCall))
  /// The record lost calls: it was written, at least once since the run
  /// started its first model attempt, by a Fabric release that kept none
  /// (0.6.1 or earlier, as during a rolling deployment). `kept` holds the
  /// calls recorded since the last such write, and may be empty. How many are
  /// missing is not known; the run's `turns_used` and `usage` still cover
  /// them.
  SomeLost(kept: List(ModelCall))
}

/// A run as stored. Read it by label: Fabric may add fields.
pub type Snapshot(answer) {
  Snapshot(
    run: RunId,
    agent: DefinitionId,
    /// Increases by one each time recovery takes over work that no live
    /// runner owned.
    incarnation: Int,
    /// The action or graph activation that owns this run; `None` for a root.
    parent: Option(Parent),
    status: Status(answer),
    /// Model attempts started, including retries and answer corrections.
    turns_used: Int,
    max_turns: Int,
    usage: TokenUsage,
    transcript: List(Message),
    actions: List(ActionRecord),
    /// The model calls with their usage and duration: all of them, or those
    /// the record kept when it lost some.
    model_calls: ModelCalls,
    /// For an agent with a model-managed view (`agent.with_view`), the
    /// messages as the run's view shows them now: every view edit
    /// applied, a result the view elided as a stub and condensed exchanges
    /// as a condensation, each naming the run whose record keeps the
    /// content, without handles, status line or overflow elision. Once
    /// the run has ended it is the final view a follow-on run continues
    /// from (ADR 0034). `None` for an agent without a view, and for a
    /// snapshot read without the agent (`fabric.cancel_stored`,
    /// `fabric.reconcile_stored`, `fabric.settle_stored`).
    view: Option(List(Message)),
  )
}
