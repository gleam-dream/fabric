//// The versioned JSON encoding of a run record: the controller state with
//// no closures and no live values, so that a stored run can be decoded by
//// a later process, including after a restart.
////
//// ```json
//// {"format": "fabric.run", "version": 1, "run": "...", "agent": {...},
////  "incarnation": 2, "limits": {...}, "turns_used": 1, "usage": {...},
////  "transcript": [...], "history": [...], "approvals_issued": 1,
////  "phase": {"tag": "acting", ...}}
//// ```
////
//// Every encoding carries a fresh random `"write"` token, which decoding
//// ignores. Two writers that encode the same state therefore write
//// different records, so a writer that reads its write back after an
//// `Unavailable` recognises its own write, never an identical one by
//// another writer.
////
//// Sums are objects with a `"tag"`; an absent optional value is `null`.
//// Decoding checks the format and version first: an unknown version is
//// `UnsupportedVersion`, anything unreadable is `Corrupt`. Compatibility
//// with the agent that continues the run is a separate check.
////
//// Version 2 adds sub-agents: the run's `parent` and `depth`, the limits
//// `max_children` and `max_depth`, each action's `child`, and the action
//// states `delegated` and `limit_reached`. A version 1 record is read as a
//// root run (no parent, depth 0) that may start no sub-agents (both limits
//// 0) and whose actions started none. Writes use the store's chosen version,
//// defaulting to the current version.
////
//// Version 3 records a child run cancelled before it started as the phase
//// `never_started`. Version 2 stored it as an ended, cancelled run with no
//// transcript, which is read as `never_started`; any other version 1 or 2
//// record reads as it did.
////
//// Version 4 keeps each assistant turn's optional adapter data alongside its
//// text and calls. Earlier formats cannot retain it and are refused when it
//// is present. Legacy transcripts decode with no adapter data.
////
//// Version 5 distinguishes agent-action and graph-activation parents. An
//// agent parent can still be written in versions 2–4; a graph parent cannot.
//// Version 6 adds `child_settled`, retained evidence on a finished parent's
//// delegation. Earlier writers refuse this state instead of inventing a
//// model-visible result.
//// Version 7 retains optional family budget limits on roots. Earlier writers
//// refuse configured limits; children inherit from their saved root.
//// Version 8 retains the original-input boundary as `initial_message_count`.
//// Earlier versions infer one original message from a nonempty transcript,
//// or zero from an empty terminal record. Earlier writers refuse imported
//// history. The boundary and its complete prefix are validated on reads and
//// checked writes; generated messages never become original input on recovery.
//// Version 9 names a delegation's child run by a domain-separated hash of
//// the parent run and the delegating action (`controller.derived_child_id`)
//// instead of the parent id and a sequence number, which a caller could
//// choose for an unrelated run. Earlier writers keep numbered ids, which
//// every reader still accepts; they refuse a derived id. A version 9 record
//// can hold both, for delegations started before and after the change.
//// Version 10 records a handover (`policy.HandOver`): the action state
//// `handed_over`, the outcome `handed_over` naming the handed-over action,
//// its call and the policy's reason, and the same fields as the stop
//// reason of a batch that stops for a handover. Earlier writers refuse a
//// handover; the controller does not issue one for them
//// (`controller.Env.handovers`), so nothing is ever refused at a commit.
//// Version 10 also lets original input end with the tool results of its
//// last assistant turn instead of a user prompt (`input.continuation`):
//// `initial_message_count` still marks the boundary, and the boundary is
//// validated as a continuation. Earlier writers refuse such a run before
//// it is stored (`fabric.HistoryUnsupported`), and earlier versions read
//// such a boundary as corrupt.
////
//// Version 11 lets original input hold the stubs and condensations of an
//// earlier run's view (`model.ElidedResultMessage`,
//// `model.CondensedMessage`, ADR 0034), tagged `elided_result` and
//// `condensed` in the transcript; each names the run whose record keeps
//// its content. Earlier writers refuse such a run before it is stored
//// (`fabric.HistoryUnsupported`), and earlier versions read the tags as
//// corrupt.
////
//// Version 12 records the status line each request of an agent with a view
//// ended with (`model.StatusLine`, ADR 0044), tagged `status_line` in the
//// transcript, before the assistant message of the reply that answered
//// it. With an earlier writer the controller records no line
//// (`controller.Env.status_lines`), so nothing is refused at a commit, and
//// earlier versions read the tag as corrupt.
////
//// A run whose correlation the caller chose (`fabric.start`) or inherited
//// from its parent stores it as `"correlation"`, in any version; a reader
//// that ignores the key derives the correlation from the run id, which is
//// also what a record without it means. A run with that derived
//// correlation writes no key, so its bytes are as before.
////
//// A sub-agent run stores its family's root run id as `"root"`, in any
//// version; a root run writes none. A sub-agent record without the key
//// (written before roots were stored, or by a reader that ignores it)
//// decodes with its parent as its root, marked inexact (`root_exact`): a
//// reader of the store derives the exact root from the stored ancestors
//// (`ancestry.resolve_root`), and the run's next commit stores it. A root
//// that is not exact is never written.
////
//// A child run stores the rest of its ancestor chain and its family's
//// source as `"ancestors"` (`ancestors.Ancestors`), in any version, fixed
//// when the run is created. A child record without the key (written before
//// chains were stored, or rewritten by a reader that ignores it) has its
//// chain read from its ancestors' records on each tool call
//// (`ancestry.chain`).
////
//// An outcome's budget is written under its own tag (`turn_limit`,
//// `token_limit`). The tag `budget_exhausted`, which wraps a budget, is
//// still read; it was written only for a sub-agent limit ending a run,
//// which no run did, and a sub-agent limit now only refuses a delegation
//// (`limit_reached`).
////
//// The run's thought total is stored as `"thought_tokens"` inside `"usage"`,
//// in any version, once a reply has reported a thought count; a record
//// without the key is a run whose thoughts were never reported. A reader
//// that ignores the key loses only that total.
////
//// From version 11, the run's cache totals are stored as
//// `"cache_read_tokens"` and `"cache_write_tokens"` inside `"usage"`, and
//// each reply's as the same keys inside its `"usage"`, once a reply has
//// reported such a count; a key is absent while none has. A record of an
//// earlier version has none, and its keys of those names are not read. A
//// writer before version 11 leaves them out, so a run it stored reads
//// back without cache counts, its other totals whole. That loss is a
//// deliberate exception to the rule that a reader can tell a dropped
//// value from one never reported (as it can for the replies): such a run's
//// counts read as `None`, never reported. It is harmless, because cache
//// counts are parts of the input and no budget or limit reads them; only
//// the status line's cached share goes missing.
////
//// The model calls (`run.ModelCalls`) are stored as `"replies"`, in any
//// version and in every write; the key is older than the entries for failed
//// calls. It is `{"tag": "every", "replies": [...]}` when the record kept
//// every call, `{"tag": "missing", "kept": [...]}` when it lost some. Each
//// call has its `turn`, its `usage` (`null` when not reported) and its
//// `duration_ms`. A `run.CallFailed` also has `"failed": true`; a reader that
//// ignores that key reads it as a reply, and the totals still add up. A
//// reader that ignores `"replies"` loses only the calls, and drops the key
//// when it writes. So a record without the key was last written by a release
//// that kept none: it reads as `missing` with nothing kept, unless the run
//// has started no model attempt (`turns_used` 0), when there was no call to
//// lose and it reads as `every` with none. Calls appended later stay under
//// `missing`, so no write turns a record that lost calls into one that holds
//// them all. Decoding refuses a call with a negative duration or token
//// count, or with cache reads and writes that add up to more than its
//// input, calls whose turns do not rise from 1 to at most `turns_used`, an
//// `every` list whose usage does not add up to the record's `"usage"`, and a
//// failed call without usage.
////
//// An approval request with a deadline (`agent.with_approval_expiry`)
//// stores it as `"expires_at"`, in Unix milliseconds, in any version; one
//// without the key never expires. An answer stores its reviewer's subject
//// as `"reviewer"` (a string, as before), its issuer, when there is one,
//// as `"reviewer_issuer"`, and the name of the approvers that verified it
//// as `"verifier"`; an answer stored before proofs has no verifier. An expired request is stored as a rejection
//// with `"expired": true`, which a reader that ignores the key reads as a
//// rejection. A replayed action (`tool.with_replay`) stores `"replays"`;
//// one without the key was never replayed. An action whose result was
//// recalled from another (`ActionRecord.recalled_from`, a read tool's
//// repeated call) stores that action's id as `"recalled_from"`, in any
//// version; one without the key was not recalled. A reader that ignores
//// the key (Fabric 0.7 and earlier) keeps the result and drops only the
//// provenance when it writes. Only a success or a typed failure taken
//// from another call carries the key: decoding refuses it on any other
//// state, and when it does not name another call of the same tool in the
//// run. A read waiting for an identical read is derived from its batch,
//// never stored. A model failure stores its
//// `"kind"` beside the `reason` and `retryable` it always had, and its
//// provider delay as `"retry_after_ms"`; one stored without a kind reads
//// as `other` (`overloaded` when it was retryable).
////
//// An action called from a tool body (a read called from code) names its
//// calling action as `"caller"`, from version 11; earlier writers refuse a
//// record that holds one.
////
//// A run whose input named the run it carries on from
//// (`input.with_source`) stores that run's id as `"source"`, from version
//// 11; earlier writers refuse such a run before it is stored
//// (`fabric.HistoryUnsupported`), and a version 11 record without the key
//// names no source.
////
//// Fabric's elisions from the view of an agent with a view
//// (`agent.with_view`) are stored as `"view_elided"`, a list of result
//// handles, in any version, once there is one. A reader that ignores the
//// key loses only those elisions: the results reappear in the view unless
//// the window forces them out again.
////
//// The `stopping` phase records `tools_stopped`, whether the executor
//// confirmed that no tool task runs. A record without it reads as not yet
//// confirmed, which refuses late settlements until recovery completes the
//// stop.

import fabric/input
import fabric/internal/ancestors
import fabric/internal/budget/config as budget_config
import fabric/internal/clock
import fabric/internal/controller.{type Phase, type State, State}
import fabric/internal/graph/attachment
import fabric/internal/ids
import fabric/internal/registry.{type Registry}
import fabric/internal/reviewer as stored_reviewer
import fabric/internal/run_id
import fabric/media.{type Media}
import fabric/model.{type Message, type ToolCall}
import fabric/reviewer
import fabric/run.{
  type ActionId, type ActionRecord, type ActionState, type Approval,
  type DefinitionId, type HostFailure, type Incompatibility, type Outcome,
  type Requirement, ActionId, ActionRecord, DefinitionId, Requirement,
}
import gleam/dynamic/decode.{type Decoder}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import sinal/correlation.{type Correlation}

pub const format = "fabric.run"

pub const version = 13

/// The writer window is narrower than the reader's accepted versions.
pub type WriteVersion {
  V2
  V3
  V4
  V5
  V6
  V7
  V8
  V9
  V10
  V11
  V12
  V13
}

pub fn writer(version: Int) -> Result(WriteVersion, Nil) {
  case version {
    2 -> Ok(V2)
    3 -> Ok(V3)
    4 -> Ok(V4)
    5 -> Ok(V5)
    6 -> Ok(V6)
    7 -> Ok(V7)
    8 -> Ok(V8)
    9 -> Ok(V9)
    10 -> Ok(V10)
    11 -> Ok(V11)
    12 -> Ok(V12)
    13 -> Ok(V13)
    _ -> Error(Nil)
  }
}

pub type EncodeError {
  Unrepresentable(version: Int, detail: String)
}

/// Encodes without changing the record's meaning for the chosen reader.
/// Version 2 used an empty cancelled transcript for a child never started.
pub fn encode_as(
  state: State,
  target: WriteVersion,
) -> Result(String, EncodeError) {
  use Nil <- result.try(
    validate_initial(state, writer_number(target))
    |> result.map_error(Unrepresentable(writer_number(target), _)),
  )
  use Nil <- result.try(case target != V13 && has_media(state) {
    True ->
      Error(Unrepresentable(
        writer_number(target),
        "a tool result's media require version 13",
      ))
    False -> Ok(Nil)
  })
  use Nil <- result.try(
    case target != V13 && target != V12 && has_status_lines(state) {
      True ->
        Error(Unrepresentable(
          writer_number(target),
          "a recorded status line requires version 12",
        ))
      False -> Ok(Nil)
    },
  )
  use Nil <- result.try(
    case
      target != V13 && target != V12 && target != V11 && has_view_history(state)
    {
      True ->
        Error(Unrepresentable(
          writer_number(target),
          "the stubs and condensations of a view require version 11",
        ))
      False -> Ok(Nil)
    },
  )
  use Nil <- result.try(
    case
      target != V13
      && target != V12
      && target != V11
      && list.any(state_actions(state), fn(action) { action.caller != None })
    {
      True ->
        Error(Unrepresentable(
          writer_number(target),
          "an action called from a tool body requires version 11",
        ))
      False -> Ok(Nil)
    },
  )
  use Nil <- result.try(
    case
      target != V13 && target != V12 && target != V11 && state.source != None
    {
      True ->
        Error(Unrepresentable(
          writer_number(target),
          "a run's source run requires version 11",
        ))
      False -> Ok(Nil)
    },
  )
  use Nil <- result.try(
    case
      target != V13
      && target != V12
      && target != V11
      && target != V10
      && has_handover(state)
    {
      True ->
        Error(Unrepresentable(
          writer_number(target),
          "a handover requires version 10",
        ))
      False -> Ok(Nil)
    },
  )
  use Nil <- result.try(
    case
      target != V13
      && target != V12
      && target != V11
      && target != V10
      && target != V9
      && has_derived_child_ids(state)
    {
      True ->
        Error(Unrepresentable(
          writer_number(target),
          "derived child run ids require version 9",
        ))
      False -> Ok(Nil)
    },
  )
  use Nil <- result.try(
    case
      target != V13
      && target != V12
      && target != V11
      && target != V10
      && target != V9
      && target != V8
      && state.initial_message_count > 1
    {
      True ->
        Error(Unrepresentable(
          writer_number(target),
          "imported history requires version 8",
        ))
      False -> Ok(Nil)
    },
  )
  use Nil <- result.try(case state.parent {
    Some(run.GraphBranch(..)) ->
      Error(Unrepresentable(
        writer_number(target),
        "fork members must be graph runs",
      ))
    _ -> Ok(Nil)
  })
  use Nil <- result.try(
    budget_config.validate(state.parent == None, state.family_budget)
    |> result.map_error(Unrepresentable(writer_number(target), _)),
  )
  use Nil <- result.try(case target, state.family_budget {
    V13, _ | V12, _ | V11, _ | V10, _ | V9, _ | V8, _ | V7, _ | _, None ->
      Ok(Nil)
    _, Some(_) ->
      Error(Unrepresentable(
        writer_number(target),
        "family budgets require version 7",
      ))
  })
  use Nil <- result.try(
    case
      target == V13
      || target == V12
      || target == V11
      || target == V10
      || target == V9
      || target == V8
      || target == V7
      || !has_family_refusal(state)
    {
      True -> Ok(Nil)
      False ->
        Error(Unrepresentable(
          writer_number(target),
          "family budget refusals require version 7",
        ))
    },
  )
  use Nil <- result.try(case target, state.parent {
    V5, _ | V6, _ | V7, _ | V8, _ | V9, _ | V10, _ | V11, _ | V12, _ | V13, _ ->
      Ok(Nil)
    _, Some(run.GraphParent(..)) ->
      Error(Unrepresentable(
        writer_number(target),
        "a graph parent requires version 5",
      ))
    _, _ -> Ok(Nil)
  })
  use Nil <- result.try(case target {
    V6 | V7 | V8 | V9 | V10 | V11 | V12 | V13 -> Ok(Nil)
    _ -> {
      let settled =
        list.any(state_actions(state), fn(action) {
          case action.state {
            run.ChildSettled(_) -> True
            _ -> False
          }
        })
      case settled {
        False -> Ok(Nil)
        True ->
          Error(Unrepresentable(
            writer_number(target),
            "settled child evidence requires version 6",
          ))
      }
    }
  })
  let has_data =
    list.any(state.transcript, fn(message) {
      case message {
        model.AssistantMessage(model.AssistantTurn(data: Some(_), ..)) -> True
        _ -> False
      }
    })
  use Nil <- result.try(case target, has_data {
    V2, True ->
      Error(Unrepresentable(2, "assistant provider data requires version 4"))
    V3, True ->
      Error(Unrepresentable(3, "assistant provider data requires version 4"))
    _, _ -> Ok(Nil)
  })
  case target, state.phase, state.transcript {
    V13, _, _ -> Ok(encode(state))
    V12, _, _ -> Ok(encode_version(state, 12, state.phase))
    V11, _, _ -> Ok(encode_version(state, 11, state.phase))
    V10, _, _ -> Ok(encode_version(state, 10, state.phase))
    V9, _, _ -> Ok(encode_version(state, 9, state.phase))
    V8, _, _ -> Ok(encode_version(state, 8, state.phase))
    V7, _, _ -> Ok(encode_version(state, 7, state.phase))
    V6, _, _ -> Ok(encode_version(state, 6, state.phase))
    V5, _, _ -> Ok(encode_version(state, 5, state.phase))
    V4, _, _ -> Ok(encode_version(state, 4, state.phase))
    V3, _, _ -> Ok(encode_version(state, 3, state.phase))
    V2, controller.NeverStarted, [] ->
      Ok(encode_version(state, 2, controller.Ended(run.Cancelled)))
    V2, controller.NeverStarted, [_, ..] ->
      Error(Unrepresentable(2, "a never-started run has a transcript"))
    V2, controller.Ended(run.Cancelled), [] ->
      Error(Unrepresentable(
        2,
        "an empty cancelled run would mean never started",
      ))
    V2, _, _ -> Ok(encode_version(state, 2, state.phase))
  }
}

fn writer_number(target: WriteVersion) -> Int {
  case target {
    V2 -> 2
    V3 -> 3
    V4 -> 4
    V5 -> 5
    V6 -> 6
    V7 -> 7
    V8 -> 8
    V9 -> 9
    V10 -> 10
    V11 -> 11
    V12 -> 12
    V13 -> 13
  }
}

pub type DecodeError {
  UnsupportedVersion(found: Int)
  Corrupt(detail: String)
}

// --- encoding ------------------------------------------------------------------

/// Encodes `state` with a fresh write token: two calls never return the
/// same text. Encode once per write, and retry that write with the same
/// text.
pub fn encode(state: State) -> String {
  encode_version(state, version, state.phase)
}

fn encode_version(state: State, version: Int, phase: Phase) -> String {
  let fields = [
    #("format", json.string(format)),
    #("version", json.int(version)),
    #("write", json.string(write_token())),
    #("run", json.string(state.run)),
    #("agent", identity(state.agent)),
    #("incarnation", json.int(state.incarnation)),
    #(
      "parent",
      json.nullable(state.parent, fn(parent) {
        case parent {
          run.AgentParent(id, action) -> {
            let fields = [
              #("run", json.string(run.id_to_string(id))),
              #("action", action_id(action)),
            ]
            case version >= 5 {
              True -> tag("agent", fields)
              False -> json.object(fields)
            }
          }
          run.GraphParent(id, activation) ->
            tag("graph", [
              #("run", json.string(run.id_to_string(id))),
              #("activation", json.int(activation)),
            ])
          run.GraphBranch(id, activation, member) ->
            tag("graph_branch", [
              #("run", json.string(run.id_to_string(id))),
              #("activation", json.int(activation)),
              #("member", json.int(member)),
            ])
        }
      }),
    ),
    #("depth", json.int(state.depth)),
    #(
      "limits",
      json.object([
        #("max_turns", json.int(state.limits.max_turns)),
        #("token_budget", json.nullable(state.limits.token_budget, json.int)),
        #("max_children", json.int(state.limits.max_children)),
        #("max_depth", json.int(state.limits.max_depth)),
      ]),
    ),
    #("turns_used", json.int(state.turns_used)),
    #(
      "usage",
      json.object([
        #("input_tokens", json.int(state.usage.input_tokens)),
        #("output_tokens", json.int(state.usage.output_tokens)),
        #("unreported_replies", json.int(state.usage.unreported_replies)),
        ..list.flatten([
          count_field("thought_tokens", state.usage.thought_tokens),
          cache_fields(
            state.usage.cache_read_tokens,
            state.usage.cache_write_tokens,
            version,
          ),
        ])
      ]),
    ),
    #(
      "transcript",
      json.array(state.transcript, fn(item) { message(item, version) }),
    ),
    #("history", json.array(state.history, action)),
    #("approvals_issued", json.int(state.approvals_issued)),
    #("phase", phase_json(phase)),
  ]
  let fields = case version >= 8 {
    True ->
      list.append(fields, [
        #("initial_message_count", json.int(state.initial_message_count)),
      ])
    False -> fields
  }
  let fields = case version >= 7 {
    True ->
      list.append(fields, [
        #(
          "family_budget",
          json.nullable(state.family_budget, budget_config.encode_declaration),
        ),
      ])
    False -> fields
  }
  // Only a correlation the caller chose is stored: a record with the
  // default one keeps the bytes it had before correlations existed.
  let fields = case state.correlation == correlation.from_key(state.run) {
    True -> fields
    False ->
      list.append(fields, [
        #("correlation", json.string(correlation.to_string(state.correlation))),
      ])
  }
  // A root run is its own root and stores none, keeping its bytes. A root
  // that is not exact is not stored either: a later reader derives it again.
  let fields = case state.root == state.run || !state.root_exact {
    True -> fields
    False -> list.append(fields, [#("root", json.string(state.root))])
  }
  let fields = list.append(fields, ancestors.fields(state.ancestors))
  // Fabric's view elisions, only when there are some, keeping the bytes of
  // every other record.
  let fields = case state.view_elided {
    [] -> fields
    elided ->
      list.append(fields, [#("view_elided", json.array(elided, json.string))])
  }
  // The run this one carries on from, only when its input named one.
  let fields = case state.source {
    None -> fields
    Some(source) -> list.append(fields, [#("source", json.string(source))])
  }
  // Written in every record: its absence is how a reader learns that a
  // release that kept no replies wrote the record last.
  let fields =
    list.append(fields, [
      #("replies", case state.model_calls {
        run.AllKept(calls) ->
          tag("every", [#("replies", json.array(calls, model_call(_, version)))])
        run.SomeLost(kept) ->
          tag("missing", [#("kept", json.array(kept, model_call(_, version)))])
      }),
    ])
  json.object(fields)
  |> json.to_string
}

fn model_call(call: run.ModelCall, version: Int) -> Json {
  json.object([
    #("turn", json.int(call.turn)),
    #(
      "usage",
      json.nullable(run.call_usage(call), fn(usage) {
        json.object([
          #("input_tokens", json.int(usage.input_tokens)),
          #("output_tokens", json.int(usage.output_tokens)),
          #("thought_tokens", json.nullable(usage.thought_tokens, json.int)),
          ..cache_fields(
            usage.cache_read_tokens,
            usage.cache_write_tokens,
            version,
          )
        ])
      }),
    ),
    #("duration_ms", json.int(duration.to_milliseconds(call.duration))),
    ..case call {
      run.CallFailed(..) -> [#("failed", json.bool(True))]
      run.CallReplied(..) -> []
    }
  ])
}

/// A count's key, written only when the count was reported.
fn count_field(name: String, count: Option(Int)) -> List(#(String, Json)) {
  case count {
    Some(count) -> [#(name, json.int(count))]
    None -> []
  }
}

/// The cache counts' keys, from version 11; an earlier version stores
/// none, and the record loses them.
fn cache_fields(
  read: Option(Int),
  write: Option(Int),
  version: Int,
) -> List(#(String, Json)) {
  case version >= 11 {
    True ->
      list.append(
        count_field("cache_read_tokens", read),
        count_field("cache_write_tokens", write),
      )
    False -> []
  }
}

fn write_token() -> String {
  ids.random()
}

/// A tool result's media, under `"media"` from version 13; a result
/// without media writes no key, so it reads as it did before.
fn media_fields(items: List(Media)) -> List(#(String, Json)) {
  case items {
    [] -> []
    _ -> [
      #(
        "media",
        json.array(items, fn(item) {
          json.object([
            #("mime_type", json.string(media.mime_type(item))),
            #("file_name", json.nullable(media.file_name(item), json.string)),
            #("data", json.string(media.base64(item))),
          ])
        }),
      ),
    ]
  }
}

/// The media a version 13 tool result holds. A record of an earlier
/// version that holds media is refused, and so is media no constructor
/// could have built.
fn media_decoder(version: Int) -> Decoder(List(Media)) {
  let item = {
    use mime_type <- decode.field("mime_type", decode.string)
    use file_name <- decode.field("file_name", decode.optional(decode.string))
    use data <- decode.field("data", decode.string)
    case media.restore(mime_type, file_name, data) {
      Ok(item) -> decode.success(item)
      Error(Nil) -> decode.failure(media.png(<<>>), "media")
    }
  }
  use items <- decode.optional_field("media", [], decode.list(item))
  case version < 13, items {
    True, [_, ..] -> decode.failure([], "media require record version 13")
    _, _ -> decode.success(items)
  }
}

fn tag(name: String, fields: List(#(String, Json))) -> Json {
  json.object([#("tag", json.string(name)), ..fields])
}

fn identity(identity: DefinitionId) -> Json {
  json.object([
    #("name", json.string(identity.name)),
    #("version", json.int(identity.version)),
  ])
}

fn message(message: Message, version: Int) -> Json {
  case message {
    model.UserMessage(text) -> tag("user", [#("text", json.string(text))])
    model.AssistantMessage(model.AssistantTurn(text, calls, data)) ->
      tag("assistant", [
        #("text", json.string(text)),
        #("calls", json.array(calls, tool_call)),
        ..case version >= 4 {
          True -> [
            #(
              "data",
              json.nullable(data, fn(data) {
                json.object([
                  #("format", json.string(data.format)),
                  #("value", json.string(data.value)),
                ])
              }),
            ),
          ]
          False -> []
        }
      ])
    model.ToolResultMessage(call_id, content, media) ->
      tag("tool_result", [
        #("call_id", json.string(call_id)),
        #("content", json.string(content)),
        ..media_fields(media)
      ])
    model.ElidedResultMessage(call_id, retained) ->
      tag("elided_result", [
        #("call_id", json.string(call_id)),
        #("retained", retained_json(retained)),
      ])
    model.CondensedMessage(call_id, summary, results) ->
      tag("condensed", [
        #("call_id", json.string(call_id)),
        #("summary", json.string(summary)),
        #("results", json.array(results, retained_json)),
      ])
    model.StatusLine(text) -> tag("status_line", [#("text", json.string(text))])
  }
}

fn retained_json(retained: model.Retained) -> Json {
  json.object([
    #("run", run_id(retained.run)),
    #("exchange", json.int(retained.exchange)),
    #("result", json.int(retained.result)),
    #("tokens", json.int(retained.tokens)),
  ])
}

/// Whether the transcript holds the stubs or condensations of a view,
/// which version 11 introduced.
fn has_view_history(state: State) -> Bool {
  list.any(state.transcript, fn(message) {
    case message {
      model.ElidedResultMessage(..) | model.CondensedMessage(..) -> True
      model.UserMessage(_)
      | model.AssistantMessage(_)
      | model.ToolResultMessage(..)
      | model.StatusLine(_) -> False
    }
  })
}

/// Whether an action or the transcript holds a tool result's media, which
/// version 13 introduced.
fn has_media(state: State) -> Bool {
  list.any(state.transcript, fn(message) {
    case message {
      model.ToolResultMessage(media: [_, ..], ..) -> True
      _ -> False
    }
  })
  || list.any(state_actions(state), fn(action) {
    case action.state {
      run.Succeeded(media: [_, ..], ..) -> True
      _ -> False
    }
  })
}

/// Whether the transcript holds a recorded status line, which version 12
/// introduced.
fn has_status_lines(state: State) -> Bool {
  list.any(state.transcript, fn(message) {
    case message {
      model.StatusLine(_) -> True
      _ -> False
    }
  })
}

fn tool_call(call: ToolCall) -> Json {
  json.object([
    #("id", json.string(call.id)),
    #("name", json.string(call.name)),
    #("arguments", json.string(call.arguments_json)),
    #("provider_id", json.nullable(call.provider_id, json.string)),
    #("provider_state", json.nullable(call.provider_state, json.string)),
  ])
}

fn run_id(id: run.RunId) -> Json {
  json.string(run.id_to_string(id))
}

fn action_id(id: ActionId) -> Json {
  json.object([
    #("turn", json.int(id.turn)),
    #("call_id", json.string(id.call_id)),
  ])
}

fn requirement(requirement: Requirement) -> Json {
  json.object([
    #("name", json.string(requirement.name)),
    #("version", json.int(requirement.version)),
  ])
}

fn action(action: ActionRecord) -> Json {
  json.object(list.append(
    [
      #("id", action_id(action.id)),
      #("call", tool_call(action.call)),
      #("state", action_state(action.state)),
      #("approvals", json.array(action.approvals, approval)),
      #("child", json.nullable(action.child, run_id)),
    ],
    list.append(
      case action.replays {
        0 -> []
        replays -> [#("replays", json.int(replays))]
      },
      list.append(
        case action.recalled_from {
          None -> []
          Some(from) -> [#("recalled_from", action_id(from))]
        },
        case action.caller {
          None -> []
          Some(caller) -> [#("caller", action_id(caller))]
        },
      ),
    ),
  ))
}

/// The reason an expired request is stored with, as the rejection a reader
/// that does not know expiry reads.
const expired_reason = "the approval request expired"

/// An answered approval request, as both agent and graph records store it.
pub fn approval(approval: Approval) -> Json {
  json.object(
    list.flatten([
      [
        #("requirement", requirement(approval.requirement)),
        #("revision", json.int(approval.revision)),
        #("answer", case approval.answer {
          run.Approve -> tag("approve", [])
          run.Reject(reason) ->
            tag("reject", [#("reason", json.string(reason))])
          run.Expired ->
            tag("reject", [#("reason", json.string(expired_reason))])
        }),
        #(
          "reviewer",
          json.nullable(
            option.map(approval.reviewer, reviewer.subject),
            json.string,
          ),
        ),
      ],
      case option.then(approval.reviewer, reviewer.issuer) {
        Some(issuer) -> [#("reviewer_issuer", json.string(issuer))]
        None -> []
      },
      case approval.verifier {
        Some(verifier) -> [#("verifier", json.string(verifier))]
        None -> []
      },
      case approval.answer {
        run.Expired -> [#("expired", json.bool(True))]
        run.Approve | run.Reject(_) -> []
      },
    ]),
  )
}

fn action_state(state: ActionState) -> Json {
  case state {
    run.Queued -> tag("queued", [])
    run.Running -> tag("running", [])
    run.AwaitingApproval(required, revision, expires) ->
      tag(
        "awaiting_approval",
        list.append(
          [
            #("requirement", requirement(required)),
            #("revision", json.int(revision)),
          ],
          case expires {
            Some(at) -> [#("expires_at", json.int(clock.to_milliseconds(at)))]
            None -> []
          },
        ),
      )
    run.Succeeded(content, media) ->
      tag("succeeded", [
        #("content", json.string(content)),
        ..media_fields(media)
      ])
    run.ToolFailed(content) ->
      tag("tool_failed", [#("content", json.string(content))])
    run.Denied(reason) -> tag("denied", [#("reason", json.string(reason))])
    run.Rejected(reason) -> tag("rejected", [#("reason", json.string(reason))])
    run.InvalidArguments(detail) ->
      tag("invalid_arguments", [#("detail", json.string(detail))])
    run.UnknownTool -> tag("unknown_tool", [])
    run.Uncertain(evidence) ->
      tag("uncertain", [#("evidence", json.string(evidence))])
    run.Reconciled(content) ->
      tag("reconciled", [#("content", json.string(content))])
    run.ChildSettled(outcome) ->
      tag("child_settled", [#("outcome", outcome_json(outcome))])
    run.NotStarted -> tag("not_started", [])
    run.Faulted(detail) -> tag("faulted", [#("detail", json.string(detail))])
    run.Delegated -> tag("delegated", [])
    run.LimitReached(limit) ->
      tag("limit_reached", [#("budget", delegation_limit(limit))])
    run.Handover(reason) ->
      tag("handed_over", [#("reason", json.string(reason))])
  }
}

fn delegation_limit(limit: run.DelegationLimit) -> Json {
  case limit {
    run.ChildLimit(limit) -> tag("child_limit", [#("limit", json.int(limit))])
    run.DepthLimit(limit) -> tag("depth_limit", [#("limit", json.int(limit))])
  }
}

fn phase_json(phase: Phase) -> Json {
  let name = phase_tag(phase)
  case phase {
    controller.AwaitingModel(turn) -> tag(name, [#("turn", json.int(turn))])
    controller.Acting(turn, actions) ->
      tag(name, [
        #("turn", json.int(turn)),
        #("actions", json.array(actions, action)),
      ])
    controller.Stopping(turn, actions, reason, tools_stopped) ->
      tag(name, [
        #("turn", json.int(turn)),
        #("actions", json.array(actions, action)),
        #("tools_stopped", json.bool(tools_stopped)),
        #("reason", case reason {
          controller.CancelRequested -> tag("cancel_requested", [])
          controller.HostFault(failure) ->
            tag("host_fault", [#("failure", host_failure(failure))])
          controller.FamilyBudget(reason) ->
            tag("family_budget", [
              #("denial", budget_config.encode_denial(reason)),
            ])
          controller.HandedOver(action:, tool:, arguments_json:, reason:) ->
            tag(
              "handed_over",
              handover_fields(action, tool, arguments_json, reason),
            )
        }),
      ])
    controller.Ended(outcome) ->
      tag(name, [#("outcome", outcome_json(outcome))])
    controller.NeverStarted -> tag(name, [])
  }
}

/// The `tag` the record writes for `phase`.
pub fn phase_tag(phase: Phase) -> String {
  case phase {
    controller.AwaitingModel(_) -> "awaiting_model"
    controller.Acting(..) -> "acting"
    controller.Stopping(..) -> "stopping"
    controller.Ended(_) -> "ended"
    controller.NeverStarted -> "never_started"
  }
}

fn outcome_json(outcome: Outcome(String)) -> Json {
  case outcome {
    run.Completed(text) -> tag("completed", [#("text", json.string(text))])
    // Stored as a completion that names why its answer is invalid, so a
    // reader that ignores the key reads the text answer it would have read
    // before typed answers.
    run.AnswerInvalid(raw:, reason:) ->
      tag("completed", [
        #("text", json.string(raw)),
        #("answer_invalid", json.string(reason)),
      ])
    run.Refused(reason) -> tag("refused", [#("reason", json.string(reason))])
    run.OutputLimited(partial) ->
      tag("output_limited", [#("partial_text", json.string(partial))])
    run.BudgetExhausted(run.TurnLimit(limit)) ->
      tag("turn_limit", [#("limit", json.int(limit))])
    run.BudgetExhausted(run.TokenLimit(limit, used)) ->
      tag("token_limit", [
        #("limit", json.int(limit)),
        #("used", json.int(used)),
      ])
    run.BudgetExhausted(run.FamilyLimit(reason)) ->
      tag("family_budget", [#("denial", budget_config.encode_denial(reason))])
    run.BudgetUnverifiable(turn) ->
      tag("budget_unverifiable", [#("turn", json.int(turn))])
    run.Cancelled -> tag("cancelled", [])
    run.Failed(failure) -> tag("failed", [#("failure", host_failure(failure))])
    run.HandedOver(action:, tool:, arguments_json:, reason:) ->
      tag("handed_over", handover_fields(action, tool, arguments_json, reason))
  }
}

/// A handover as an outcome and as a stop reason store it.
fn handover_fields(
  action: run.ActionRef,
  tool: String,
  arguments_json: String,
  reason: String,
) -> List(#(String, Json)) {
  [
    #("run", run_id(action.run)),
    #("action", action_id(action.id)),
    #("tool", json.string(tool)),
    #("arguments", json.string(arguments_json)),
    #("reason", json.string(reason)),
  ]
}

fn handover_decoder(
  build: fn(run.ActionRef, String, String, String) -> a,
) -> Decoder(a) {
  use run <- decode.field("run", run_id_decoder())
  use id <- decode.field("action", action_id_decoder())
  use tool <- decode.field("tool", decode.string)
  use arguments <- decode.field("arguments", decode.string)
  use reason <- decode.field("reason", decode.string)
  decode.success(build(run.ActionRef(run, id), tool, arguments, reason))
}

fn host_failure(failure: HostFailure) -> Json {
  case failure {
    run.PolicyFailed(id, reason) ->
      tag("policy_failed", [
        #("id", action_id(id)),
        #("reason", json.string(reason)),
      ])
    run.OutputEncodingFailed(id, detail) ->
      tag("output_encoding_failed", [
        #("id", action_id(id)),
        #("detail", json.string(detail)),
      ])
    run.ToolChanged(id, detail) ->
      tag("tool_changed", [
        #("id", action_id(id)),
        #("detail", json.string(detail)),
      ])
    run.ModelFailed(error) ->
      tag(
        "model_failed",
        list.append(
          [
            #("reason", json.string(model.error_detail(error))),
            #("retryable", json.bool(model.is_retryable(error))),
            #("kind", json.string(model_kind_name(model.error_kind(error)))),
          ],
          case model.retry_after(error) {
            Some(delay) -> [
              #("retry_after_ms", json.int(duration.to_milliseconds(delay))),
            ]
            None -> []
          },
        ),
      )
    run.ModelProtocolViolation(reason) ->
      tag("model_protocol_violation", [#("reason", json.string(reason))])
  }
}

fn model_kind_name(kind: model.ErrorKind) -> String {
  case kind {
    model.Unreachable -> "unreachable"
    model.TimedOut -> "timed_out"
    model.RateLimited -> "rate_limited"
    model.Overloaded -> "overloaded"
    model.Rejected -> "rejected"
    model.InvalidRequest -> "invalid_request"
    model.InvalidReply -> "invalid_reply"
    model.Crashed -> "crashed"
    model.Other -> "other"
  }
}

/// A kind this version does not know (a later one wrote it) reads as
/// `Other`.
fn model_kind(name: String) -> model.ErrorKind {
  case name {
    "unreachable" -> model.Unreachable
    "timed_out" -> model.TimedOut
    "rate_limited" -> model.RateLimited
    "overloaded" -> model.Overloaded
    "rejected" -> model.Rejected
    "invalid_request" -> model.InvalidRequest
    "invalid_reply" -> model.InvalidReply
    "crashed" -> model.Crashed
    _ -> model.Other
  }
}

// --- decoding ------------------------------------------------------------------

pub fn decode(text: String) -> Result(State, DecodeError) {
  let header = {
    use found_format <- decode.field("format", decode.string)
    use found_version <- decode.field("version", decode.int)
    decode.success(#(found_format, found_version))
  }
  case json.parse(text, header) {
    Error(error) -> Error(Corrupt(describe(error)))
    Ok(#(found, _)) if found != format ->
      Error(Corrupt("not a Fabric run record: format " <> found))
    Ok(#(_, found)) if found < 1 || found > version ->
      Error(UnsupportedVersion(found))
    Ok(#(_, found)) ->
      json.parse(text, state_decoder(found))
      |> result.map_error(fn(error) { Corrupt(describe(error)) })
      |> result.map(never_started_before_3(_, found))
      |> result.try(fn(state) {
        case found < 7 && has_family_refusal(state) {
          True -> Error(Corrupt("family budget refusals require version 7"))
          False -> Ok(state)
        }
      })
      |> result.try(linked(_, found))
  }
}

/// Before version 3, a child run cancelled before it started was stored
/// as an ended, cancelled run with no transcript. Every run that started
/// has its prompt in its transcript, so that record is read as
/// `NeverStarted`.
fn never_started_before_3(state: State, found: Int) -> State {
  case found < 3, state.phase, state.transcript {
    True, controller.Ended(run.Cancelled), [] ->
      State(..state, phase: controller.NeverStarted)
    _, _, _ -> state
  }
}

/// An agent delegation names its child by the derived id of the parent and
/// the action (version 9), or by its parent's id and a positive sequence
/// number (every version). A graph attachment uses the activation's stable
/// reserved id instead. Descendants started by this agent still follow the
/// agent naming rule. Cross-runtime ancestry is checked separately with a
/// bounded walk.
fn linked(state: State, found: Int) -> Result(State, DecodeError) {
  let names = fn(child, parent, action) {
    extends(child, parent)
    || found >= 9
    && child == controller.derived_child_id(parent, action)
  }
  use Nil <- result.try(
    validate_initial(state, found) |> result.map_error(Corrupt),
  )
  use Nil <- result.try(
    validate_model_calls(state) |> result.map_error(Corrupt),
  )
  use Nil <- result.try(validate_recalls(state) |> result.map_error(Corrupt))
  use Nil <- result.try(validate_callers(state) |> result.map_error(Corrupt))
  use Nil <- result.try(
    budget_config.validate(state.parent == None, state.family_budget)
    |> result.map_error(Corrupt),
  )
  let parent = case state.parent {
    Some(run.GraphBranch(..)) -> False
    Some(run.AgentParent(parent, action)) ->
      names(state.run, run.id_to_string(parent), action)
    Some(run.GraphParent(parent, activation)) ->
      activation > 0
      && result.is_ok(run.parse_id(run.id_to_string(parent)))
      && state.run
      == attachment.reserved_id(run.id_to_string(parent), activation)
    None -> True
  }
  let actions = state_actions(state)
  let children =
    list.all(actions, fn(action) {
      case action.child {
        Some(child) -> names(run.id_to_string(child), state.run, action.id)
        None -> True
      }
    })
  use Nil <- result.try(
    case
      list.all(actions, fn(action) {
        case action.state, action.child, state.phase {
          run.ChildSettled(_), Some(_), controller.Ended(_) -> True
          run.ChildSettled(_), _, _ -> False
          _, _, _ -> True
        }
      })
    {
      True -> Ok(Nil)
      False ->
        Error(Corrupt(
          "settled child evidence requires a finished parent and child reference",
        ))
    },
  )
  case parent, children {
    True, True -> Ok(state)
    False, _ ->
      Error(Corrupt(
        "the run " <> state.run <> " does not match its parent's reservation",
      ))
    _, False ->
      Error(Corrupt(
        "a child of the run " <> state.run <> " does not extend its id",
      ))
  }
}

/// An action recalled from another (`recalled_from`) took its result from
/// that call: it is a success or a typed failure, and names a different
/// action of the same run that called the same tool. No other state carries
/// the key; in particular no writer stores a read that waits.
fn validate_recalls(state: State) -> Result(Nil, String) {
  let actions = state_actions(state)
  list.try_each(actions, fn(action) {
    case action.recalled_from, action.state {
      None, _ -> Ok(Nil)
      Some(_), run.Succeeded(..) | Some(_), run.ToolFailed(_) -> Ok(Nil)
      Some(_), _ ->
        Error("only a result taken from another call names that call")
    }
  })
  |> result.try(fn(_) {
    case
      list.all(actions, fn(action) {
        case action.recalled_from {
          None -> True
          Some(from) ->
            from != action.id
            && list.any(actions, fn(other) {
              other.id == from && other.call.name == action.call.name
            })
        }
      })
    {
      True -> Ok(Nil)
      False ->
        Error(
          "a recalled action does not name another call of the same tool in its run",
        )
    }
  })
}

/// A call from a tool body names its caller: another action of the same
/// turn that the model called.
fn validate_callers(state: State) -> Result(Nil, String) {
  let actions = state_actions(state)
  case
    list.all(actions, fn(action) {
      case action.caller {
        None -> True
        Some(caller) ->
          caller != action.id
          && caller.turn == action.id.turn
          && list.any(actions, fn(other) {
            other.id == caller && other.caller == None
          })
      }
    })
  {
    True -> Ok(Nil)
    False ->
      Error(
        "a call from a tool body does not name a call the model made in its turn",
      )
  }
}

/// The original prefix is closed history followed by exactly one current
/// user prompt. It must not include generated messages or unfinished calls.
/// Original input ends with the current user prompt, or, from version 10,
/// with the tool results of its last assistant turn (`input.continuation`).
fn validate_initial(state: State, version: Int) -> Result(Nil, String) {
  case state.phase, state.transcript, state.initial_message_count {
    controller.NeverStarted, [], 0 -> Ok(Nil)
    controller.Ended(_), [], 0 -> Ok(Nil)
    controller.NeverStarted, _, _ ->
      Error("a never-started run has no original input")
    _, _, count if count < 1 -> Error("a started run requires original input")
    _, messages, count -> {
      case count <= list.length(messages) {
        False -> Error("initial message count exceeds transcript length")
        True -> {
          let original = list.take(messages, count)
          case list.last(original) {
            Ok(model.UserMessage(prompt)) ->
              input.new(list.take(original, count - 1), prompt)
              |> result.replace(Nil)
              |> result.replace_error("invalid original input transcript")
            Ok(model.ToolResultMessage(..)) if version >= 10 ->
              input.continuation(original)
              |> result.replace(Nil)
              |> result.replace_error("invalid original input transcript")
            Ok(model.ToolResultMessage(..)) ->
              Error(
                "original input that continues from tool results requires version 10",
              )
            _ -> Error("original input must end with the current user prompt")
          }
        }
      }
    }
  }
}

/// A stored model call has a non-negative duration and token counts, and no
/// more cached input than input. The calls are different attempts of the run,
/// in order: their turns rise, from 1 at least to `turns_used` at most. A
/// record that kept every call holds the ones its totals were summed from, so
/// their usage adds up to `usage`; calls kept by a record that lost some are a
/// part of it.
fn validate_model_calls(state: State) -> Result(Nil, String) {
  let calls = case state.model_calls {
    run.AllKept(calls) -> calls
    run.SomeLost(kept) -> kept
  }
  use Nil <- result.try(
    list.try_each(calls, fn(call) {
      let usage = case run.call_usage(call) {
        Some(usage) ->
          controller.usage_problem(usage)
          |> result.map_error(fn(problem) { "a reply reports " <> problem })

        None -> Ok(Nil)
      }
      case duration.to_milliseconds(call.duration) < 0 {
        True -> Error("a reply has a negative duration")
        False -> usage
      }
    }),
  )
  use last <- result.try(
    list.try_fold(calls, 0, fn(previous, call) {
      case call.turn > previous {
        True -> Ok(call.turn)
        False ->
          Error("replies must answer different turns, in order, from turn 1")
      }
    }),
  )
  use Nil <- result.try(case last <= state.turns_used {
    True -> Ok(Nil)
    False -> Error("a reply answers a turn the run has not used")
  })
  case state.model_calls {
    run.SomeLost(_) -> Ok(Nil)
    run.AllKept(calls) -> {
      let total =
        list.fold(calls, run.no_tokens(), fn(total, call) {
          controller.add_usage(total, run.call_usage(call))
        })
      case total == state.usage {
        True -> Ok(Nil)
        False ->
          Error("the usage of every reply must add up to the run's usage")
      }
    }
  }
}

fn has_family_refusal(state: State) -> Bool {
  let phase = case state.phase {
    controller.Stopping(reason: controller.FamilyBudget(_), ..) -> True
    controller.Ended(outcome) -> family_outcome(outcome)
    _ -> False
  }
  phase
  || list.any(state_actions(state), fn(action) {
    case action.state {
      run.ChildSettled(outcome) -> family_outcome(outcome)
      _ -> False
    }
  })
}

fn family_outcome(outcome: Outcome(String)) -> Bool {
  case outcome {
    run.BudgetExhausted(run.FamilyLimit(_)) -> True
    _ -> False
  }
}

fn state_actions(state: State) -> List(ActionRecord) {
  case state.phase {
    controller.Acting(_, actions) | controller.Stopping(actions:, ..) ->
      list.append(state.history, actions)
    controller.AwaitingModel(_)
    | controller.Ended(_)
    | controller.NeverStarted -> state.history
  }
}

/// Whether a delegation of `state`, or `state` itself as a child, uses a
/// derived child run id, which only version 9 represents.
fn has_handover(state: State) -> Bool {
  let outcome = fn(outcome) {
    case outcome {
      run.HandedOver(..) -> True
      _ -> False
    }
  }
  let in_phase = case state.phase {
    controller.Ended(ended) -> outcome(ended)
    controller.Stopping(reason: controller.HandedOver(..), ..) -> True
    _ -> False
  }
  in_phase
  || list.any(state_actions(state), fn(action) {
    case action.state {
      run.Handover(_) -> True
      run.ChildSettled(settled) -> outcome(settled)
      _ -> False
    }
  })
}

fn has_derived_child_ids(state: State) -> Bool {
  let own = case state.parent {
    Some(run.AgentParent(parent, action)) ->
      state.run == controller.derived_child_id(run.id_to_string(parent), action)
    _ -> False
  }
  own
  || list.any(state_actions(state), fn(action) {
    action.child
    == Some(
      run_id.from_string(controller.derived_child_id(state.run, action.id)),
    )
  })
}

fn extends(child: String, parent: String) -> Bool {
  case string.starts_with(child, parent <> "-") {
    False -> False
    True -> {
      let number = string.drop_start(child, string.length(parent) + 1)
      number != ""
      && !string.starts_with(number, "0")
      && list.all(string.to_graphemes(number), fn(digit) {
        string.contains("0123456789", digit)
      })
    }
  }
}

fn describe(error: json.DecodeError) -> String {
  case error {
    json.UnexpectedEndOfInput -> "unexpected end of input"
    json.UnexpectedByte(byte) -> "unexpected byte " <> byte
    json.UnexpectedSequence(sequence) -> "unexpected sequence " <> sequence
    json.UnableToDecode(errors) ->
      errors
      |> list.map(fn(error) {
        "expected "
        <> error.expected
        <> ", found "
        <> error.found
        <> " at "
        <> string.join(error.path, ".")
      })
      |> string.join("; ")
  }
}

/// A field added in version 2: required from version 2 on, `default` in a
/// version 1 record.
fn since_2(
  found: Int,
  name: String,
  default: a,
  decoder: Decoder(a),
  next: fn(a) -> Decoder(b),
) -> Decoder(b) {
  case found {
    1 -> next(default)
    _ -> decode.field(name, decoder, next)
  }
}

fn state_decoder(found: Int) -> Decoder(State) {
  use run <- decode.field("run", decode.string)
  use agent <- decode.field("agent", identity_decoder())
  use incarnation <- decode.field("incarnation", decode.int)
  use parent <- since_2(
    found,
    "parent",
    None,
    decode.optional(parent_decoder(found)),
  )
  use depth <- since_2(found, "depth", 0, decode.int)
  use limits <- decode.field("limits", {
    use max_turns <- decode.field("max_turns", decode.int)
    use token_budget <- decode.field(
      "token_budget",
      decode.optional(decode.int),
    )
    use max_children <- since_2(found, "max_children", 0, decode.int)
    use max_depth <- since_2(found, "max_depth", 0, decode.int)
    decode.success(controller.Limits(
      max_turns:,
      token_budget:,
      max_children:,
      max_depth:,
    ))
  })
  use turns_used <- decode.field("turns_used", decode.int)
  use usage <- decode.field("usage", {
    use input <- decode.field("input_tokens", decode.int)
    use output <- decode.field("output_tokens", decode.int)
    use unreported <- decode.field("unreported_replies", decode.int)
    use thought <- decode.optional_field(
      "thought_tokens",
      None,
      decode.map(decode.int, Some),
    )
    use cache_read <- since_11_count(found, "cache_read_tokens")
    use cache_write <- since_11_count(found, "cache_write_tokens")
    decode.success(run.TokenUsage(
      input,
      output,
      unreported,
      thought,
      cache_read,
      cache_write,
    ))
  })
  use transcript <- decode.field(
    "transcript",
    decode.list(message_decoder(found)),
  )
  let legacy_count = case transcript {
    [] -> 0
    _ -> 1
  }
  use initial_message_count <- decode.then(case found >= 8 {
    True -> decode.field("initial_message_count", decode.int, decode.success)
    False -> {
      use count <- decode.optional_field(
        "initial_message_count",
        legacy_count,
        decode.int,
      )
      case count == legacy_count {
        True -> decode.success(count)
        False -> decode.failure(0, "imported history requires record version 8")
      }
    }
  })
  use history <- decode.field("history", decode.list(action_decoder(found)))
  use approvals_issued <- decode.field("approvals_issued", decode.int)
  use phase <- decode.field("phase", phase_decoder(found))
  use family_budget <- decode.then(budget_config.field(found >= 7))
  use correlation <- decode.optional_field(
    "correlation",
    correlation.from_key(run),
    correlation_decoder(),
  )
  // A sub-agent record written before roots were stored names its parent:
  // the root of a family one level deep, and inexact deeper down.
  use stored_root <- decode.optional_field(
    "root",
    None,
    decode.map(decode.string, Some),
  )
  let #(root, root_exact) = lineage_root(run, parent, stored_root)
  use ancestors <- ancestors.field(parent)
  use stored_calls <- decode.optional_field(
    "replies",
    None,
    decode.map(model_calls_decoder(found), Some),
  )
  // A record without the key was last written by a release that kept no
  // replies. Only a run that started no model attempt had none to lose.
  let model_calls = case stored_calls, turns_used {
    Some(calls), _ -> calls
    None, 0 -> run.AllKept([])
    None, _ -> run.SomeLost([])
  }
  use view_elided <- decode.optional_field(
    "view_elided",
    [],
    decode.list(decode.string),
  )
  use source <- decode.then(case found >= 11 {
    True ->
      decode.optional_field(
        "source",
        None,
        decode.map(decode.string, Some),
        decode.success,
      )
    False -> decode.success(None)
  })
  decode.success(State(
    run:,
    agent:,
    incarnation:,
    parent:,
    depth:,
    limits:,
    turns_used:,
    usage:,
    model_calls:,
    transcript:,
    initial_message_count:,
    history:,
    approvals_issued:,
    phase:,
    family_budget:,
    correlation:,
    root:,
    root_exact:,
    ancestors:,
    view_elided:,
    source:,
  ))
}

fn model_calls_decoder(version: Int) -> Decoder(run.ModelCalls) {
  use found <- tagged(run.SomeLost([]))
  case found {
    "every" ->
      Ok({
        use calls <- decode.field(
          "replies",
          decode.list(model_call_decoder(version)),
        )
        decode.success(run.AllKept(calls))
      })
    "missing" ->
      Ok({
        use kept <- decode.field(
          "kept",
          decode.list(model_call_decoder(version)),
        )
        decode.success(run.SomeLost(kept))
      })
    _ -> Error(Nil)
  }
}

/// A count stored from version 11, absent when not reported; an earlier
/// version's key of that name is not read.
fn since_11_count(
  found: Int,
  name: String,
  next: fn(Option(Int)) -> Decoder(a),
) -> Decoder(a) {
  case found >= 11 {
    True ->
      decode.optional_field(name, None, decode.map(decode.int, Some), next)
    False -> next(None)
  }
}

fn model_call_decoder(found: Int) -> Decoder(run.ModelCall) {
  use turn <- decode.field("turn", decode.int)
  use usage <- decode.field(
    "usage",
    decode.optional({
      use input <- decode.field("input_tokens", decode.int)
      use output <- decode.field("output_tokens", decode.int)
      use thought <- decode.field("thought_tokens", decode.optional(decode.int))
      use cache_read_tokens <- since_11_count(found, "cache_read_tokens")
      use cache_write_tokens <- since_11_count(found, "cache_write_tokens")
      decode.success(model.Usage(
        input_tokens: input,
        output_tokens: output,
        thought_tokens: thought,
        cache_read_tokens:,
        cache_write_tokens:,
      ))
    }),
  )
  use milliseconds <- decode.field("duration_ms", decode.int)
  use failed <- decode.optional_field("failed", False, decode.bool)
  let duration = duration.milliseconds(milliseconds)
  case failed, usage {
    False, _ -> decode.success(run.CallReplied(turn:, usage:, duration:))
    True, Some(usage) ->
      decode.success(run.CallFailed(turn:, usage:, duration:))
    True, None ->
      decode.failure(
        run.CallReplied(turn:, usage: None, duration:),
        "the usage of a failed call",
      )
  }
}

/// The root a record names, and whether it is exact: the stored one, the
/// run itself for a root run, or, for a child record that stores none, its
/// parent, not exact.
pub fn lineage_root(
  id: String,
  parent: Option(run.Parent),
  stored: Option(String),
) -> #(String, Bool) {
  case stored, parent {
    Some(root), _ -> #(root, True)
    None, None -> #(id, True)
    None, Some(link) -> #(run.id_to_string(link.run), False)
  }
}

pub fn correlation_decoder() -> Decoder(Correlation) {
  use text <- decode.then(decode.string)
  case correlation.from_string(text) {
    Ok(value) -> decode.success(value)
    Error(_) -> decode.failure(correlation.from_key(text), "a correlation")
  }
}

fn parent_decoder(found: Int) -> Decoder(run.Parent) {
  use id <- decode.field("run", decode.string)
  case found < 5 {
    True -> {
      use action <- decode.field("action", action_id_decoder())
      decode.success(run.AgentParent(run_id.from_string(id), action))
    }
    False -> {
      use tag <- decode.field("tag", decode.string)
      case tag {
        "agent" -> {
          use action <- decode.field("action", action_id_decoder())
          decode.success(run.AgentParent(run_id.from_string(id), action))
        }
        "graph" -> {
          use activation <- decode.field("activation", decode.int)
          decode.success(run.GraphParent(run_id.from_string(id), activation))
        }
        _ ->
          decode.failure(
            run.AgentParent(run_id.from_string(id), run.ActionId(0, "")),
            "a parent attachment",
          )
      }
    }
  }
}

fn tagged(zero: a, cases: fn(String) -> Result(Decoder(a), Nil)) -> Decoder(a) {
  use found <- decode.field("tag", decode.string)
  case cases(found) {
    Ok(decoder) -> decoder
    Error(Nil) -> decode.failure(zero, "a known tag, not " <> found)
  }
}

fn string_field(name: String, build: fn(String) -> a) -> Decoder(a) {
  decode.field(name, decode.string, fn(value) { decode.success(build(value)) })
}

fn identity_decoder() -> Decoder(DefinitionId) {
  use name <- decode.field("name", decode.string)
  use version <- decode.field("version", decode.int)
  decode.success(DefinitionId(name, version))
}

fn message_decoder(version: Int) -> Decoder(Message) {
  use found <- tagged(model.UserMessage(""))
  case found {
    "user" -> Ok(string_field("text", model.UserMessage))
    "assistant" ->
      Ok({
        use text <- decode.field("text", decode.string)
        use calls <- decode.field("calls", decode.list(tool_call_decoder()))
        let data_decoder = case version >= 4 {
          True ->
            decode.field(
              "data",
              decode.optional(provider_data_decoder()),
              decode.success,
            )
          False ->
            decode.optional_field(
              "data",
              None,
              decode.optional(provider_data_decoder()),
              decode.success,
            )
        }
        use data <- decode.then(data_decoder)
        case version < 4, data {
          True, Some(_) ->
            decode.failure(
              model.UserMessage(""),
              "provider data requires record version 4",
            )
          _, _ ->
            decode.success(
              model.AssistantMessage(model.AssistantTurn(text, calls, data)),
            )
        }
      })
    "tool_result" ->
      Ok({
        use call_id <- decode.field("call_id", decode.string)
        use content <- decode.field("content", decode.string)
        use media <- decode.then(media_decoder(version))
        decode.success(model.ToolResultMessage(call_id, content, media))
      })
    "elided_result" if version >= 11 ->
      Ok({
        use call_id <- decode.field("call_id", decode.string)
        use retained <- decode.field("retained", retained_decoder())
        decode.success(model.ElidedResultMessage(call_id, retained))
      })
    "condensed" if version >= 11 ->
      Ok({
        use call_id <- decode.field("call_id", decode.string)
        use summary <- decode.field("summary", decode.string)
        use results <- decode.field("results", decode.list(retained_decoder()))
        decode.success(model.CondensedMessage(call_id, summary, results))
      })
    "status_line" if version >= 12 ->
      Ok({
        use text <- decode.field("text", decode.string)
        decode.success(model.StatusLine(text))
      })
    _ -> Error(Nil)
  }
}

fn retained_decoder() -> Decoder(model.Retained) {
  use run <- decode.field("run", run_id_decoder())
  use exchange <- decode.field("exchange", decode.int)
  use result <- decode.field("result", decode.int)
  use tokens <- decode.field("tokens", decode.int)
  case exchange >= 1 && result >= 1 && tokens >= 0 {
    True -> decode.success(model.Retained(run:, exchange:, result:, tokens:))
    False ->
      decode.failure(
        model.Retained(run:, exchange: 1, result: 1, tokens: 0),
        "a retained result's handle and size",
      )
  }
}

fn provider_data_decoder() -> Decoder(model.ProviderData) {
  use format <- decode.field("format", decode.string)
  use value <- decode.field("value", decode.string)
  decode.success(model.ProviderData(format, value))
}

fn tool_call_decoder() -> Decoder(ToolCall) {
  use id <- decode.field("id", decode.string)
  use name <- decode.field("name", decode.string)
  use arguments <- decode.field("arguments", decode.string)
  use provider_id <- decode.field("provider_id", decode.optional(decode.string))
  use provider_state <- decode.field(
    "provider_state",
    decode.optional(decode.string),
  )
  decode.success(
    model.tool_call(id:, name:, arguments_json: arguments)
    |> model.with_provider_replay(id: provider_id, state: provider_state),
  )
}

fn run_id_decoder() -> Decoder(run.RunId) {
  decode.map(decode.string, run_id.from_string)
}

fn action_id_decoder() -> Decoder(ActionId) {
  use turn <- decode.field("turn", decode.int)
  use call_id <- decode.field("call_id", decode.string)
  decode.success(ActionId(turn, call_id))
}

fn requirement_decoder() -> Decoder(Requirement) {
  use name <- decode.field("name", decode.string)
  use version <- decode.field("version", decode.int)
  decode.success(Requirement(name, version))
}

fn action_decoder(found: Int) -> Decoder(ActionRecord) {
  use id <- decode.field("id", action_id_decoder())
  use call <- decode.field("call", tool_call_decoder())
  use state <- decode.field("state", action_state_decoder(found))
  use approvals <- decode.field("approvals", decode.list(approval_decoder()))
  use child <- since_2(found, "child", None, decode.optional(run_id_decoder()))
  use replays <- decode.optional_field("replays", 0, decode.int)
  use recalled_from <- decode.optional_field(
    "recalled_from",
    None,
    decode.map(action_id_decoder(), Some),
  )
  use caller <- decode.then(case found >= 11 {
    True ->
      decode.optional_field(
        "caller",
        None,
        decode.map(action_id_decoder(), Some),
        decode.success,
      )
    False -> decode.success(None)
  })
  decode.success(ActionRecord(
    id,
    call,
    state,
    approvals,
    child,
    replays,
    recalled_from,
    caller,
  ))
}

pub fn approval_decoder() -> Decoder(Approval) {
  use required <- decode.field("requirement", requirement_decoder())
  use revision <- decode.field("revision", decode.int)
  use answer <- decode.field("answer", {
    use found <- tagged(run.Approve)
    case found {
      "approve" -> Ok(decode.success(run.Approve))
      "reject" -> Ok(string_field("reason", run.Reject))
      _ -> Error(Nil)
    }
  })
  use subject <- decode.field("reviewer", decode.optional(decode.string))
  use issuer <- decode.optional_field(
    "reviewer_issuer",
    None,
    decode.optional(decode.string),
  )
  use verifier <- decode.optional_field(
    "verifier",
    None,
    decode.optional(decode.string),
  )
  use expired <- decode.optional_field("expired", False, decode.bool)
  let reviewer =
    option.map(subject, fn(subject) { stored_reviewer.restore(subject, issuer) })
  let answer = case expired {
    True -> run.Expired
    False -> answer
  }
  decode.success(run.Approval(required, revision, answer, reviewer, verifier))
}

fn action_state_decoder(version: Int) -> Decoder(ActionState) {
  use found <- tagged(run.NotStarted)
  case found {
    "queued" -> Ok(decode.success(run.Queued))
    "running" -> Ok(decode.success(run.Running))
    "awaiting_approval" ->
      Ok({
        use required <- decode.field("requirement", requirement_decoder())
        use revision <- decode.field("revision", decode.int)
        use expires <- decode.optional_field(
          "expires_at",
          None,
          decode.optional(decode.map(decode.int, clock.to_timestamp)),
        )
        decode.success(run.AwaitingApproval(required, revision, expires))
      })
    "succeeded" ->
      Ok({
        use content <- decode.field("content", decode.string)
        use media <- decode.then(media_decoder(version))
        decode.success(run.Succeeded(content, media))
      })
    "tool_failed" -> Ok(string_field("content", run.ToolFailed))
    "denied" -> Ok(string_field("reason", run.Denied))
    "rejected" -> Ok(string_field("reason", run.Rejected))
    "invalid_arguments" -> Ok(string_field("detail", run.InvalidArguments))
    "unknown_tool" -> Ok(decode.success(run.UnknownTool))
    "uncertain" -> Ok(string_field("evidence", run.Uncertain))
    "reconciled" -> Ok(string_field("content", run.Reconciled))
    "child_settled" if version >= 6 ->
      Ok({
        use outcome <- decode.field("outcome", outcome_decoder(version))
        decode.success(run.ChildSettled(outcome))
      })
    "not_started" -> Ok(decode.success(run.NotStarted))
    "faulted" -> Ok(string_field("detail", run.Faulted))
    "delegated" -> Ok(decode.success(run.Delegated))
    "limit_reached" ->
      Ok(
        decode.field("budget", delegation_limit_decoder(), fn(limit) {
          decode.success(run.LimitReached(limit))
        }),
      )
    "handed_over" if version >= 10 -> Ok(string_field("reason", run.Handover))
    _ -> Error(Nil)
  }
}

fn budget_decoder() -> Decoder(run.Budget) {
  use found <- tagged(run.TurnLimit(0))
  case found {
    "turn_limit" ->
      Ok(
        decode.field("limit", decode.int, fn(limit) {
          decode.success(run.TurnLimit(limit))
        }),
      )
    "token_limit" ->
      Ok({
        use limit <- decode.field("limit", decode.int)
        use used <- decode.field("used", decode.int)
        decode.success(run.TokenLimit(limit, used))
      })
    "family_budget" ->
      Ok(
        decode.field("denial", budget_config.denial_decoder(), fn(denial) {
          decode.success(run.FamilyLimit(denial))
        }),
      )
    _ -> Error(Nil)
  }
}

fn delegation_limit_decoder() -> Decoder(run.DelegationLimit) {
  use found <- tagged(run.ChildLimit(0))
  let limit = fn(build) {
    decode.field("limit", decode.int, fn(limit) { decode.success(build(limit)) })
  }
  case found {
    "child_limit" -> Ok(limit(run.ChildLimit))
    "depth_limit" -> Ok(limit(run.DepthLimit))
    _ -> Error(Nil)
  }
}

fn phase_decoder(version: Int) -> Decoder(Phase) {
  use found <- tagged(controller.AwaitingModel(0))
  case found {
    "awaiting_model" ->
      Ok(
        decode.field("turn", decode.int, fn(turn) {
          decode.success(controller.AwaitingModel(turn))
        }),
      )
    "acting" ->
      Ok({
        use turn <- decode.field("turn", decode.int)
        use actions <- decode.field(
          "actions",
          decode.list(action_decoder(version)),
        )
        decode.success(controller.Acting(turn, actions))
      })
    "stopping" ->
      Ok({
        use turn <- decode.field("turn", decode.int)
        use actions <- decode.field(
          "actions",
          decode.list(action_decoder(version)),
        )
        use reason <- decode.field("reason", {
          use found <- tagged(controller.CancelRequested)
          case found {
            "cancel_requested" -> Ok(decode.success(controller.CancelRequested))
            "family_budget" if version >= 7 ->
              Ok(
                decode.field(
                  "denial",
                  budget_config.denial_decoder(),
                  fn(denial) { decode.success(controller.FamilyBudget(denial)) },
                ),
              )
            "host_fault" ->
              Ok(
                decode.field("failure", host_failure_decoder(), fn(failure) {
                  decode.success(controller.HostFault(failure))
                }),
              )
            "handed_over" if version >= 10 ->
              Ok(
                handover_decoder(fn(action, tool, arguments_json, reason) {
                  controller.HandedOver(
                    action:,
                    tool:,
                    arguments_json:,
                    reason:,
                  )
                }),
              )
            _ -> Error(Nil)
          }
        })
        // Absent before settlements were awaited: read as not yet
        // confirmed, which refuses settlements; recovery confirms it.
        use tools_stopped <- decode.optional_field(
          "tools_stopped",
          False,
          decode.bool,
        )
        decode.success(controller.Stopping(turn, actions, reason, tools_stopped))
      })
    "ended" ->
      Ok(
        decode.field("outcome", outcome_decoder(version), fn(outcome) {
          decode.success(controller.Ended(outcome))
        }),
      )
    "never_started" -> Ok(decode.success(controller.NeverStarted))
    _ -> Error(Nil)
  }
}

fn outcome_decoder(version: Int) -> Decoder(Outcome(String)) {
  use found <- tagged(run.Cancelled)
  case found {
    "completed" ->
      Ok({
        use text <- decode.field("text", decode.string)
        use invalid <- decode.optional_field(
          "answer_invalid",
          None,
          decode.optional(decode.string),
        )
        decode.success(case invalid {
          None -> run.Completed(text)
          Some(reason) -> run.AnswerInvalid(raw: text, reason:)
        })
      })
    "refused" -> Ok(string_field("reason", run.Refused))
    "output_limited" -> Ok(string_field("partial_text", run.OutputLimited))
    "turn_limit" ->
      Ok(
        decode.field("limit", decode.int, fn(limit) {
          decode.success(run.BudgetExhausted(run.TurnLimit(limit)))
        }),
      )
    "token_limit" ->
      Ok({
        use limit <- decode.field("limit", decode.int)
        use used <- decode.field("used", decode.int)
        decode.success(run.BudgetExhausted(run.TokenLimit(limit, used)))
      })
    "budget_exhausted" ->
      Ok(
        decode.field("budget", budget_decoder(), fn(budget) {
          decode.success(run.BudgetExhausted(budget))
        }),
      )
    "family_budget" ->
      Ok(
        decode.field("denial", budget_config.denial_decoder(), fn(denial) {
          decode.success(run.BudgetExhausted(run.FamilyLimit(denial)))
        }),
      )
    "budget_unverifiable" ->
      Ok(
        decode.field("turn", decode.int, fn(turn) {
          decode.success(run.BudgetUnverifiable(turn))
        }),
      )
    "cancelled" -> Ok(decode.success(run.Cancelled))
    "failed" ->
      Ok(
        decode.field("failure", host_failure_decoder(), fn(failure) {
          decode.success(run.Failed(failure))
        }),
      )
    "handed_over" if version >= 10 ->
      Ok(
        handover_decoder(fn(action, tool, arguments_json, reason) {
          run.HandedOver(action:, tool:, arguments_json:, reason:)
        }),
      )
    _ -> Error(Nil)
  }
}

fn host_failure_decoder() -> Decoder(HostFailure) {
  use found <- tagged(run.ModelProtocolViolation(""))
  case found {
    "policy_failed" ->
      Ok({
        use id <- decode.field("id", action_id_decoder())
        use reason <- decode.field("reason", decode.string)
        decode.success(run.PolicyFailed(id, reason))
      })
    "output_encoding_failed" ->
      Ok({
        use id <- decode.field("id", action_id_decoder())
        use detail <- decode.field("detail", decode.string)
        decode.success(run.OutputEncodingFailed(id, detail))
      })
    "tool_changed" ->
      Ok({
        use id <- decode.field("id", action_id_decoder())
        use detail <- decode.field("detail", decode.string)
        decode.success(run.ToolChanged(id, detail))
      })
    "model_failed" ->
      Ok({
        use reason <- decode.field("reason", decode.string)
        use retryable <- decode.field("retryable", decode.bool)
        use kind <- decode.optional_field(
          "kind",
          None,
          decode.optional(decode.string),
        )
        use delay <- decode.optional_field(
          "retry_after_ms",
          None,
          decode.optional(decode.int),
        )
        let kind = case kind, retryable {
          Some(name), _ -> model_kind(name)
          None, True -> model.Overloaded
          None, False -> model.Other
        }
        let error = model.error(kind, reason)
        decode.success(
          run.ModelFailed(case delay {
            Some(ms) -> model.with_retry_after(error, duration.milliseconds(ms))
            None -> error
          }),
        )
      })
    "model_protocol_violation" ->
      Ok(string_field("reason", run.ModelProtocolViolation))
    _ -> Error(Nil)
  }
}

// --- compatibility ---------------------------------------------------------------

/// Whether `state` can continue under an agent with `agent` identity and
/// `registry`: the identity must match, and every action that has not
/// started yet (queued or awaiting approval) must name a registered tool
/// that accepts its arguments. A running action is not checked: under
/// another runner it becomes an uncertain effect and never runs again.
pub fn check(
  state: State,
  agent: DefinitionId,
  registry: Registry(context),
) -> Result(State, List(Incompatibility)) {
  let identity = case state.agent == agent {
    True -> []
    False -> [run.OtherAgent(state.agent)]
  }
  let current = case state.phase {
    controller.Acting(_, actions) | controller.Stopping(actions:, ..) -> actions
    controller.AwaitingModel(_)
    | controller.Ended(_)
    | controller.NeverStarted -> []
  }
  let tools =
    list.filter_map(current, fn(action) {
      let name = action.call.name
      let pending = case action.state, action.child {
        run.Queued, _ | run.AwaitingApproval(..), _ -> True
        // A delegation whose child is active needs its delegation to map
        // the child's outcome, and to start the child again if it was
        // never stored.
        run.Delegated, _ | run.Running, Some(_) -> True
        _, _ -> False
      }
      case pending {
        True ->
          case registry.admit(registry, name, action.call.arguments_json) {
            Ok(Nil) -> Error(Nil)
            Error(registry.NotRegistered) ->
              Ok(run.ToolNotRegistered(action.id, name))
            Error(registry.MalformedArguments(detail)) ->
              Ok(run.ArgumentsNotAccepted(action.id, name, detail))
          }
        False -> Error(Nil)
      }
    })
  case list.append(identity, tools) {
    [] -> Ok(state)
    problems -> Error(problems)
  }
}
