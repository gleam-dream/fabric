//// Break-glass erasure (ADR 0047): the one write that changes content a
//// finished run has recorded. It replaces an exact text with a marker in
//// every record of an agent family, with no agent definition, runner or
//// callback. Every run of the family must have ended and be unheld before
//// any record is written; then each record commits on its own, so an
//// interrupted erasure is finished by repeating it.
////
//// Content is what the model received or produced, and what Fabric wrote
//// about it: messages, call arguments, results and reasons, the answer. A
//// content string that is JSON is rewritten in its keys and string values,
//// so the text matches whatever escaping the JSON used; then any occurrence
//// left in the string as it is stored, such as one in a number or in text
//// that only reads as JSON, is replaced as text. Removing the text outranks
//// keeping JSON valid: a bare marker, or a rewritten key equal to another,
//// can leave content that a strict reader refuses. Ids, tool names, usage,
//// phases and opaque provider replay data are never touched, and a string
//// without the text keeps its exact bytes.

import fabric/internal/controller.{type State}
import fabric/internal/observe
import fabric/internal/run_id
import fabric/internal/runner
import fabric/internal/store
import fabric/internal/tool_call.{type ToolCall}
import fabric/model.{type Message}
import fabric/run
import fabric/store/backend
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import json/blueprint/value.{type Value}

/// A text to erase and the marker that replaces it. The text is never
/// empty, and the marker can never form the text, alone or with what
/// surrounds it, so a replaced string holds no match and erasing twice
/// replaces nothing the second time.
pub opaque type Erasure {
  Erasure(text: String, marker: String)
}

pub fn new(text text: String, marker marker: String) -> Result(Erasure, Nil) {
  case text == "" || rebuilds(text, marker) {
    True -> Error(Nil)
    False -> Ok(Erasure(text:, marker:))
  }
}

/// Whether `marker` could form `text` once it replaces a match: by holding
/// it, by sitting inside it, or by joining a start or an end of the text to
/// the content beside it. An empty marker joins only its neighbours, which
/// `plain` handles by replacing until no match is left.
fn rebuilds(text: String, marker: String) -> Bool {
  let points = string.to_utf_codepoints(marker)
  marker != ""
  && {
    string.contains(marker, text)
    || string.contains(text, marker)
    || joins(text, points, 1, list.length(points))
  }
}

/// Whether a proper prefix of the marker (`points`) ends the text, or a
/// proper suffix of it starts the text, for every split from `at`.
fn joins(text: String, points: List(UtfCodepoint), at: Int, size: Int) -> Bool {
  case at < size {
    False -> False
    True ->
      string.ends_with(text, string.from_utf_codepoints(list.take(points, at)))
      || string.starts_with(
        text,
        string.from_utf_codepoints(list.drop(points, at)),
      )
      || joins(text, points, at + 1, size)
  }
}

pub type Error {
  /// A run of the family has not ended, or a runner still holds it.
  NotFinished
  Unreadable(runner.ReadError)
  Contended
}

const retries = 3

const max_depth = 64

/// Erases `erasure` from the run `id` and its descendants, and returns how
/// many occurrences it replaced.
pub fn erase(
  runs: store.Store,
  id: String,
  erasure: Erasure,
) -> Result(Int, Error) {
  use family <- result.try(family(runs, id, None, max_depth))
  list.try_fold(family, 0, fn(total, member) {
    let #(entry, state) = member
    erase_run(runs, entry, state, erasure)
    |> result.map(fn(replaced) { total + replaced })
  })
}

/// Every record of the family, each checked to be finished and unheld,
/// before anything is written. A delegation whose child was never stored
/// holds no copy.
fn family(
  runs: store.Store,
  id: String,
  parent: Option(run.Parent),
  left: Int,
) -> Result(List(#(store.Entry, State)), Error) {
  use Nil <- result.try(case left > 0 {
    True -> Ok(Nil)
    False -> Error(Unreadable(runner.Corrupt("family exceeds 64 levels")))
  })
  use #(entry, state) <- result.try(load(runs, id))
  use Nil <- result.try(case parent {
    Some(_) if state.parent != parent ->
      Error(
        Unreadable(runner.Corrupt("child does not name the parent delegation")),
      )
    _ -> Ok(Nil)
  })
  use Nil <- result.try(erasable(entry, state))
  use descendants <- result.try(
    list.try_map(state.history, fn(action) {
      case action.child {
        None -> Ok([])
        Some(child) ->
          case
            family(
              runs,
              run.id_to_string(child),
              Some(run.AgentParent(run_id.from_string(id), action.id)),
              left - 1,
            )
          {
            Error(Unreadable(runner.NotFound)) -> Ok([])
            other -> other
          }
      }
    }),
  )
  Ok([#(entry, state), ..list.flatten(descendants)])
}

fn load(runs: store.Store, id: String) -> Result(#(store.Entry, State), Error) {
  runner.load(runs, id) |> result.map_error(Unreadable)
}

fn erasable(entry: store.Entry, state: State) -> Result(Nil, Error) {
  case state.phase, entry.live, entry.holding {
    controller.Ended(_), None, store.Unheld
    | controller.NeverStarted, None, store.Unheld
    | controller.Ended(_), None, store.HeldElsewhere(live: False, ..)
    | controller.NeverStarted, None, store.HeldElsewhere(live: False, ..)
    -> Ok(Nil)
    _, _, _ -> Error(NotFinished)
  }
}

/// Erases `erasure` from one run that `erasable` admitted as `entry`, and
/// returns how many occurrences it replaced.
pub fn erase_run(
  runs: store.Store,
  entry: store.Entry,
  before: State,
  erasure: Erasure,
) -> Result(Int, Error) {
  erase_attempt(runs, entry, before, erasure, retries)
}

fn erase_attempt(
  runs: store.Store,
  entry: store.Entry,
  before: State,
  erasure: Erasure,
  tries: Int,
) -> Result(Int, Error) {
  case state(erasure, before) {
    #(_, 0) -> Ok(0)
    #(after, replaced) -> {
      use encoded <- result.try(
        store.encode(runs, after)
        |> result.map_error(fn(error) { Unreadable(runner.StoreFailed(error)) }),
      )
      case
        store.commit(runs, after.run, entry.revision, encoded, ownership(entry))
      {
        Ok(_) -> {
          observe.committed(Some(before), after)
          Ok(replaced)
        }
        Error(backend.Conflict(_))
          | Error(backend.LeaseRefused(_))
          if tries > 1
        -> {
          use #(entry, state) <- result.try(load(runs, before.run))
          use Nil <- result.try(erasable(entry, state))
          erase_attempt(runs, entry, state, erasure, tries - 1)
        }
        Error(backend.Conflict(_)) | Error(backend.LeaseRefused(_)) ->
          Error(Contended)
        Error(error) -> Error(Unreadable(runner.StoreFailed(error)))
      }
    }
  }
}

/// The commit leaves the lease as `erasable` found it. A run nobody holds
/// is released; one whose lease expired is claimed as already expired,
/// which the store refuses if a claim took it since, so the erasure never
/// clears a lease it did not check.
fn ownership(entry: store.Entry) -> store.Ownership {
  case entry.holding {
    store.HeldElsewhere(..) -> store.Detached(in_flight: True, seize: False)
    store.Unheld | store.HeldHere ->
      store.Detached(in_flight: False, seize: False)
  }
}

// --- the pure rewrite ---------------------------------------------------------

/// The run's state with the text erased from its content, and how many
/// occurrences were replaced.
pub fn state(erasure: Erasure, state: State) -> #(State, Int) {
  let #(transcript, in_transcript) = each(state.transcript, message(erasure, _))
  let #(history, in_history) = each(state.history, action(erasure, _))
  let #(phase, in_phase) = case state.phase {
    controller.Ended(outcome) -> {
      let #(outcome, n) = outcome_content(erasure, outcome)
      #(controller.Ended(outcome), n)
    }
    phase -> #(phase, 0)
  }
  #(
    controller.State(..state, transcript:, history:, phase:),
    in_transcript + in_history + in_phase,
  )
}

fn each(items: List(a), rewrite: fn(a) -> #(a, Int)) -> #(List(a), Int) {
  let #(reversed, total) =
    list.fold(items, #([], 0), fn(acc, item) {
      let #(item, n) = rewrite(item)
      #([item, ..acc.0], acc.1 + n)
    })
  #(list.reverse(reversed), total)
}

fn message(erasure: Erasure, message: Message) -> #(Message, Int) {
  case message {
    model.UserMessage(text) -> map(content(erasure, text), model.UserMessage)
    model.AssistantMessage(turn) -> {
      let #(text, in_text) = content(erasure, turn.text)
      let #(calls, in_calls) = each(turn.calls, call(erasure, _))
      #(
        model.AssistantMessage(model.AssistantTurn(..turn, text:, calls:)),
        in_text + in_calls,
      )
    }
    // Erasure works on text; a result's images are kept as they are.
    model.ToolResultMessage(call_id, text, images) ->
      map(content(erasure, text), model.ToolResultMessage(call_id, _, images))
    model.CondensedMessage(call_id, summary, results) ->
      map(content(erasure, summary), model.CondensedMessage(call_id, _, results))
    model.StatusLine(text) -> map(content(erasure, text), model.StatusLine)
    model.ElidedResultMessage(..) -> #(message, 0)
  }
}

fn call(erasure: Erasure, call: ToolCall) -> #(ToolCall, Int) {
  map(content(erasure, call.arguments_json), fn(arguments_json) {
    tool_call.ToolCall(..call, arguments_json:)
  })
}

fn action(
  erasure: Erasure,
  action: run.ActionRecord,
) -> #(run.ActionRecord, Int) {
  let #(call, in_call) = call(erasure, action.call)
  let #(state, in_state) = action_state(erasure, action.state)
  let #(approvals, in_approvals) = each(action.approvals, approval(erasure, _))
  #(
    run.ActionRecord(..action, call:, state:, approvals:),
    in_call + in_state + in_approvals,
  )
}

fn action_state(
  erasure: Erasure,
  state: run.ActionState,
) -> #(run.ActionState, Int) {
  let erase = content(erasure, _)
  case state {
    run.Succeeded(text, images) -> map(erase(text), run.Succeeded(_, images))
    run.ToolFailed(text) -> map(erase(text), run.ToolFailed)
    run.Denied(text) -> map(erase(text), run.Denied)
    run.Rejected(text) -> map(erase(text), run.Rejected)
    run.InvalidArguments(text) -> map(erase(text), run.InvalidArguments)
    run.Uncertain(text) -> map(erase(text), run.Uncertain)
    run.Reconciled(text) -> map(erase(text), run.Reconciled)
    run.Faulted(text) -> map(erase(text), run.Faulted)
    run.Handover(text) -> map(erase(text), run.Handover)
    run.ChildSettled(outcome) ->
      map(outcome_content(erasure, outcome), run.ChildSettled)
    run.Queued
    | run.Running
    | run.AwaitingApproval(..)
    | run.UnknownTool
    | run.NotStarted
    | run.Delegated
    | run.LimitReached(_) -> #(state, 0)
  }
}

fn approval(erasure: Erasure, approval: run.Approval) -> #(run.Approval, Int) {
  case approval.answer {
    run.Reject(reason) ->
      map(content(erasure, reason), fn(reason) {
        run.Approval(..approval, answer: run.Reject(reason))
      })
    run.Approve | run.Expired -> #(approval, 0)
  }
}

fn outcome_content(
  erasure: Erasure,
  outcome: run.Outcome(String),
) -> #(run.Outcome(String), Int) {
  let erase = content(erasure, _)
  case outcome {
    run.Completed(answer) -> map(erase(answer), run.Completed)
    run.AnswerInvalid(raw, reason) -> {
      let #(raw, in_raw) = erase(raw)
      let #(reason, in_reason) = erase(reason)
      #(run.AnswerInvalid(raw, reason), in_raw + in_reason)
    }
    run.Refused(reason) -> map(erase(reason), run.Refused)
    run.OutputLimited(text) -> map(erase(text), run.OutputLimited)
    run.Failed(failure) -> map(host_failure(erasure, failure), run.Failed)
    run.HandedOver(reference, tool, arguments_json, reason) -> {
      let #(arguments_json, in_arguments) = erase(arguments_json)
      let #(reason, in_reason) = erase(reason)
      #(
        run.HandedOver(reference, tool, arguments_json, reason),
        in_arguments + in_reason,
      )
    }
    run.BudgetExhausted(_) | run.BudgetUnverifiable(_) | run.Cancelled -> #(
      outcome,
      0,
    )
  }
}

fn host_failure(
  erasure: Erasure,
  failure: run.HostFailure,
) -> #(run.HostFailure, Int) {
  let erase = content(erasure, _)
  case failure {
    run.PolicyFailed(id, reason) -> map(erase(reason), run.PolicyFailed(id, _))
    run.OutputEncodingFailed(id, detail) ->
      map(erase(detail), run.OutputEncodingFailed(id, _))
    run.ToolChanged(id, detail) -> map(erase(detail), run.ToolChanged(id, _))
    run.ModelProtocolViolation(reason) ->
      map(erase(reason), run.ModelProtocolViolation)
    run.ModelFailed(error) -> map(model_error(erasure, error), run.ModelFailed)
  }
}

/// A model failure with its detail erased; its kind and retry delay stay.
fn model_error(
  erasure: Erasure,
  error: model.ModelError,
) -> #(model.ModelError, Int) {
  case content(erasure, model.error_detail(error)) {
    #(_, 0) -> #(error, 0)
    #(detail, replaced) -> {
      let rebuilt = model.error(model.error_kind(error), detail)
      #(
        case model.retry_after(error) {
          Some(delay) -> model.with_retry_after(rebuilt, delay)
          None -> rebuilt
        },
        replaced,
      )
    }
  }
}

fn map(rewritten: #(a, Int), wrap: fn(a) -> b) -> #(b, Int) {
  #(wrap(rewritten.0), rewritten.1)
}

/// One content string. JSON is rewritten in its keys and string values
/// and encoded again only when one changed, so an escaped occurrence is
/// found; then what is left is rewritten as text, which reaches text that
/// only reads as JSON, such as a tool's text result "12345".
pub fn content(erasure: Erasure, text: String) -> #(String, Int) {
  let #(text, in_json) = case value.parse(text, value.unlimited()) {
    Ok(json) ->
      case json_value(erasure, json) {
        #(_, 0) -> #(text, 0)
        #(json, replaced) -> #(value.to_string(json), replaced)
      }
    Error(_) -> #(text, 0)
  }
  let #(text, in_text) = plain(erasure, text)
  #(text, in_json + in_text)
}

fn json_value(erasure: Erasure, json: Value) -> #(Value, Int) {
  case json {
    value.String(text) -> map(plain(erasure, text), value.String)
    value.Array(items) -> map(each(items, json_value(erasure, _)), value.Array)
    value.Object(members) ->
      map(
        each(members, fn(member) {
          let #(key, in_key) = plain(erasure, member.0)
          let #(rewritten, in_value) = json_value(erasure, member.1)
          #(#(key, rewritten), in_key + in_value)
        }),
        value.Object,
      )
    value.Null | value.Bool(_) | value.Number(_) -> #(json, 0)
  }
}

/// Replaces every match, and again while a replacement left one: only an
/// empty marker can, by joining the neighbours of a match it removed, and
/// each pass then shortens the text, so the loop ends with no match.
fn plain(erasure: Erasure, text: String) -> #(String, Int) {
  case list.length(string.split(text, erasure.text)) - 1 {
    0 -> #(text, 0)
    replaced -> {
      let #(text, again) =
        plain(erasure, string.replace(text, erasure.text, erasure.marker))
      #(text, replaced + again)
    }
  }
}
