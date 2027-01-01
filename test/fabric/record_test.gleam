//// The versioned run record codec.

import fabric/internal/controller.{type State}
import fabric/internal/graph/attachment
import fabric/internal/record
import fabric/internal/registry
import fabric/media
import fabric/model
import fabric/run.{ActionId, Requirement}
import fabric/support
import fabric/support/apps
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should

fn call(id: String, name: String) -> model.ToolCall {
  model.tool_call(id: id, name: name, arguments_json: "{\"city\":\"Paris\"}")
  |> model.with_provider_replay(
    id: Some("fc_" <> id),
    state: Some("signature-" <> id),
  )
}

fn action(id: String, state: run.ActionState) -> run.ActionRecord {
  run.ActionRecord(
    ActionId(1, id),
    call(id, "lookup_weather"),
    state,
    [],
    None,
    0,
    None,
    None,
  )
}

/// Every action state, both answers, with and without a reviewer.
fn every_action() -> List(run.ActionRecord) {
  let requirement = Requirement("transfer", 2)
  [
    action("a", run.Queued),
    action("b", run.Running),
    action("c", run.AwaitingApproval(requirement, 3, None)),
    action("d", run.Succeeded("{\"summary\":\"sunny\"}", [])),
    action("e", run.ToolFailed("{\"error\":\"nope\"}")),
    action("f", run.Denied("blocked")),
    action("g", run.Rejected("too risky")),
    action("h", run.InvalidArguments("$.city: expected a string")),
    action("i", run.UnknownTool),
    action("j", run.Uncertain("gateway timed out")),
    action("k", run.Reconciled("{\"receipt\":\"r\"}")),
    action("l", run.NotStarted),
    action("m", run.Faulted("cannot encode")),
    run.ActionRecord(
      ..action("n", run.Delegated),
      child: Some(support.id("run-01-3-1")),
    ),
    run.ActionRecord(
      ..action("o", run.Succeeded("{}", [])),
      child: Some(support.id("run-01-3-2")),
    ),
    action("p", run.LimitReached(run.ChildLimit(2))),
    action("q", run.LimitReached(run.DepthLimit(1))),
    run.ActionRecord(
      ..action("r", run.Succeeded("{\"summary\":\"sunny\"}", [])),
      recalled_from: Some(ActionId(1, "d")),
    ),
    run.ActionRecord(
      ..action("s", run.ToolFailed("{\"error\":\"nope\"}")),
      recalled_from: Some(ActionId(1, "e")),
    ),
    run.ActionRecord(
      ActionId(2, "a"),
      call("a", "transfer_funds"),
      run.Queued,
      [
        run.Approval(
          requirement,
          1,
          run.Approve,
          Some(support.reviewer("alice")),
          Some("hellhound"),
        ),
        run.Approval(
          requirement,
          2,
          run.Reject("no \"quotes\" \u{1F600}"),
          None,
          None,
        ),
      ],
      None,
      0,
      None,
      None,
    ),
  ]
}

fn base() -> State {
  controller.State(
    run: "run-01-3",
    agent: run.DefinitionId("desk", 3),
    incarnation: 4,
    parent: Some(run.AgentParent(support.id("run-01"), ActionId(3, "delegate"))),
    depth: 1,
    limits: controller.Limits(
      max_turns: 8,
      token_budget: Some(20_000),
      max_children: 3,
      max_depth: 2,
    ),
    turns_used: 2,
    usage: run.TokenUsage(120, 40, 1, None, None, None),
    model_calls: run.SomeLost([]),
    initial_message_count: 1,
    transcript: [
      model.UserMessage("pay bob\nplease"),
      model.AssistantMessage(model.AssistantTurn(
        "",
        [call("a", "lookup_weather")],
        None,
      )),
      model.ToolResultMessage("a", "{\"summary\":\"sunny\"}", []),
      model.AssistantMessage(model.AssistantTurn(
        "thinking",
        [call("b", "transfer_funds")],
        None,
      )),
    ],
    history: every_action(),
    approvals_issued: 3,
    phase: controller.AwaitingModel(3),
    family_budget: None,
    correlation: correlation.from_key("run-01-3"),
    root: "run-01",
    root_exact: True,
    ancestors: None,
    view_elided: [],
    source: None,
  )
}

fn phases() -> List(controller.Phase) {
  let failures = [
    run.PolicyFailed(ActionId(1, "a"), "down"),
    run.OutputEncodingFailed(ActionId(1, "b"), "bad"),
    run.ToolChanged(ActionId(1, "c"), "tool is not registered"),
    run.ModelFailed(model.error(model.Overloaded, "reset")),
    run.ModelProtocolViolation("empty batch"),
  ]
  let outcomes = [
    run.Completed("done"),
    run.Refused("no"),
    run.OutputLimited("partial"),
    run.BudgetExhausted(run.TurnLimit(8)),
    run.BudgetExhausted(run.TokenLimit(100, 120)),
    run.BudgetUnverifiable(2),
    run.Cancelled,
    ..list.map(failures, run.Failed)
  ]
  list.flatten([
    [
      controller.AwaitingModel(1),
      controller.Acting(2, every_action()),
      controller.Stopping(2, every_action(), controller.CancelRequested, True),
    ],
    list.map(failures, fn(failure) {
      controller.Stopping(1, [], controller.HostFault(failure), False)
    }),
    list.map(outcomes, controller.Ended),
    [controller.NeverStarted],
  ])
}

pub fn every_record_shape_survives_a_round_trip_test() {
  let base = base()
  let states = [
    base,
    controller.State(
      ..base,
      parent: None,
      depth: 0,
      limits: controller.Limits(
        max_turns: 1,
        token_budget: None,
        max_children: 0,
        max_depth: 0,
      ),
    ),
    ..list.map(phases(), fn(phase) {
      case phase {
        controller.NeverStarted ->
          controller.State(
            ..base,
            phase:,
            transcript: [],
            initial_message_count: 0,
          )
        _ -> controller.State(..base, phase:)
      }
    })
  ]
  list.each(states, fn(state) {
    record.decode(record.encode(state)) |> should.equal(Ok(state))
  })
}

/// Fabric's view elisions are stored in every writer version once there is
/// one, and a record without the key reads as having none.
pub fn view_elisions_are_an_optional_key_test() {
  let state = controller.State(..base(), view_elided: ["x1.1", "x3.2"])
  let encoded = record.encode(state)
  let key = ",\"view_elided\":[\"x1.1\",\"x3.2\"]"
  string.contains(encoded, key) |> should.be_true
  list.each([record.V2, record.V8, record.V10], fn(writer) {
    let assert Ok(written) = record.encode_as(state, writer)
    record.decode(written) |> should.equal(Ok(state))
  })
  record.decode(string.replace(encoded, key, ""))
  |> should.equal(Ok(base()))
  string.contains(record.encode(base()), "view_elided") |> should.be_false
}

/// A recalled action stores the id of the action it was recalled from, in
/// every writer version. A record written by Fabric 0.7, which has no such
/// key, reads with no recall and the same results; a 0.7 node that writes
/// the record back drops the key, and with it only the provenance.
pub fn a_recall_is_stored_and_a_record_without_it_reads_as_none_test() {
  let state = base()
  let encoded = record.encode(state)
  let key = ",\"recalled_from\":{\"turn\":1,\"call_id\":\"d\"}"
  string.contains(encoded, key) |> should.be_true
  list.each([record.V2, record.V8, record.V10], fn(writer) {
    let assert Ok(written) = record.encode_as(state, writer)
    record.decode(written) |> should.equal(Ok(state))
  })
  let without =
    controller.State(
      ..state,
      history: list.map(state.history, fn(action) {
        run.ActionRecord(..action, recalled_from: None)
      }),
    )
  let written_by_0_7 =
    encoded
    |> string.replace(key, "")
    |> string.replace(",\"recalled_from\":{\"turn\":1,\"call_id\":\"e\"}", "")
  string.contains(written_by_0_7, "recalled_from") |> should.be_false
  record.decode(written_by_0_7) |> should.equal(Ok(without))
}

/// A recall names another call of the same tool in the run, or the record
/// is corrupt.
/// Only an action that took its result from another call names one: a
/// success or a typed failure. On any other state the key is corrupt, a
/// queued action's included: no writer stores a wait.
pub fn a_recall_on_an_action_without_a_taken_result_is_corrupt_test() {
  list.each(
    [
      run.Queued,
      run.Running,
      run.Reconciled("{}"),
      run.Uncertain("lost"),
      run.NotStarted,
      run.Denied("no"),
    ],
    fn(state) {
      let recalled =
        controller.State(
          ..base(),
          history: list.append(base().history, [
            run.ActionRecord(
              ..action("t", state),
              recalled_from: Some(ActionId(1, "d")),
            ),
          ]),
        )
      let assert Error(record.Corrupt(_)) =
        record.decode(record.encode(recalled))
    },
  )
}

pub fn a_recall_that_names_no_earlier_call_of_its_tool_is_corrupt_test() {
  let encoded = record.encode(base())
  let key = "\"recalled_from\":{\"turn\":1,\"call_id\":\"d\"}"
  list.each(
    [
      // No such action.
      "\"recalled_from\":{\"turn\":1,\"call_id\":\"zz\"}",
      // Itself.
      "\"recalled_from\":{\"turn\":1,\"call_id\":\"r\"}",
      // Another tool.
      "\"recalled_from\":{\"turn\":2,\"call_id\":\"a\"}",
    ],
    fn(bad) {
      let assert Error(record.Corrupt(_)) =
        record.decode(string.replace(encoded, key, bad))
    },
  )
}

pub fn a_graph_parent_is_retained_and_refused_by_legacy_writers_test() {
  let parent = support.id("graph-owner")
  let state =
    controller.State(
      ..base(),
      run: attachment.reserved_id(support.text(parent), 3),
      parent: Some(run.GraphParent(parent, 3)),
      history: [],
    )
  record.decode(record.encode(state)) |> should.equal(Ok(state))
  list.each([record.V2, record.V3, record.V4], fn(writer) {
    let assert Error(record.Unrepresentable(_, _)) =
      record.encode_as(state, writer)
  })
  let assert Error(record.Corrupt(_)) =
    record.decode(record.encode(controller.State(..state, run: "unrelated")))
  let assert Error(record.Corrupt(_)) =
    record.decode(record.encode(
      controller.State(..state, parent: Some(run.GraphParent(parent, 0))),
    ))
}

pub fn assistant_turn_data_survives_storage_and_cannot_be_downgraded_test() {
  let turn =
    model.AssistantTurn(
      "thinking",
      [call("a", "lookup_weather")],
      Some(model.ProviderData("example.v1", "opaque signed data")),
    )
  let state =
    controller.State(..base(), transcript: [
      model.UserMessage("go"),
      model.AssistantMessage(turn),
    ])
  record.decode(record.encode(state)) |> should.equal(Ok(state))
  list.each([record.V2, record.V3], fn(writer) {
    record.encode_as(state, writer) |> should.be_error
  })
}

pub fn legacy_records_cannot_hide_provider_data_and_malformed_data_is_corrupt_test() {
  let state =
    controller.State(..base(), transcript: [
      model.UserMessage("go"),
      model.AssistantMessage(model.AssistantTurn(
        "",
        [call("a", "lookup_weather")],
        Some(model.ProviderData("example.v1", "opaque")),
      )),
    ])
  let encoded = record.encode(state)
  list.each(
    [
      string.replace(encoded, "\"version\":13", "\"version\":3"),
      string.replace(encoded, "\"version\":13", "\"version\":2"),
      string.replace(encoded, "\"format\":\"example.v1\"", "\"format\":7"),
      string.replace(encoded, "\"value\":\"opaque\"", "\"value\":null"),
    ],
    fn(corrupt) {
      let assert Error(record.Corrupt(_)) = record.decode(corrupt)
    },
  )
  list.each([record.V2, record.V3], fn(writer) {
    let assert Ok(legacy) = record.encode_as(base(), writer)
    record.decode(legacy) |> should.equal(Ok(base()))
  })
}

pub fn the_record_is_versioned_json_test() {
  let encoded = record.encode(base())
  string.starts_with(encoded, "{\"format\":\"fabric.run\",\"version\":13,")
  |> should.be_true
}

pub fn another_version_is_unsupported_test() {
  let encoded =
    record.encode(base())
    |> string.replace("\"version\":13,", "\"version\":14,")
  record.decode(encoded) |> should.equal(Error(record.UnsupportedVersion(14)))
}

/// A version 1 record (written before sub-agents) is read as a root run
/// that may start no sub-agents and whose actions started none.
pub fn a_version_1_record_is_read_as_a_root_run_without_sub_agents_test() {
  let version_1 =
    "{\"format\":\"fabric.run\",\"version\":1,\"run\":\"run-old\","
    <> "\"agent\":{\"name\":\"desk\",\"version\":1},\"incarnation\":1,"
    <> "\"limits\":{\"max_turns\":8,\"token_budget\":null},\"turns_used\":1,"
    <> "\"usage\":{\"input_tokens\":0,\"output_tokens\":0,\"unreported_replies\":0},"
    <> "\"transcript\":[{\"tag\":\"user\",\"text\":\"pay\"}],\"history\":[],"
    <> "\"approvals_issued\":1,\"phase\":{\"tag\":\"acting\",\"turn\":1,\"actions\":["
    <> "{\"id\":{\"turn\":1,\"call_id\":\"t\"},\"call\":{\"id\":\"t\","
    <> "\"name\":\"transfer_funds\",\"arguments\":\"{}\",\"provider_id\":null,"
    <> "\"provider_state\":null},\"state\":{\"tag\":\"awaiting_approval\","
    <> "\"requirement\":{\"name\":\"transfer\",\"version\":1},\"revision\":1},"
    <> "\"approvals\":[]}]}}"
  let transfer =
    model.tool_call(id: "t", name: "transfer_funds", arguments_json: "{}")
  let expected =
    controller.State(
      run: "run-old",
      agent: run.DefinitionId("desk", 1),
      incarnation: 1,
      parent: None,
      depth: 0,
      limits: controller.Limits(
        max_turns: 8,
        token_budget: None,
        max_children: 0,
        max_depth: 0,
      ),
      turns_used: 1,
      usage: run.TokenUsage(0, 0, 0, None, None, None),
      model_calls: run.SomeLost([]),
      initial_message_count: 1,
      transcript: [model.UserMessage("pay")],
      history: [],
      approvals_issued: 1,
      phase: controller.Acting(1, [
        run.ActionRecord(
          ActionId(1, "t"),
          transfer,
          run.AwaitingApproval(Requirement("transfer", 1), 1, None),
          [],
          None,
          0,
          None,
          None,
        ),
      ]),
      family_budget: None,
      correlation: correlation.from_key("run-old"),
      root: "run-old",
      root_exact: True,
      ancestors: None,
      view_elided: [],
      source: None,
    )
  record.decode(version_1) |> should.equal(Ok(expected))
  // It is written back in the current version.
  record.decode(record.encode(expected)) |> should.equal(Ok(expected))
}

pub fn unreadable_records_are_corrupt_test() {
  let encoded = record.encode(base())
  let corrupt = [
    "",
    "not json",
    "{}",
    "{\"format\":\"other\",\"version\":1}",
    string.drop_end(encoded, 5),
    string.replace(
      encoded,
      "\"tag\":\"awaiting_model\"",
      "\"tag\":\"dreaming\"",
    ),
    string.replace(encoded, "\"turns_used\":2", "\"turns_used\":\"two\""),
  ]
  list.each(corrupt, fn(text) {
    let assert Error(record.Corrupt(detail)) = record.decode(text)
    detail |> should.not_equal("")
  })
}

/// A child run's id extends its parent's with a sequence number. A record
/// whose parent or child links break that rule is corrupt, so a corrupt or
/// cyclic link can never send a family walk around forever.
pub fn family_links_must_extend_the_run_id_test() {
  let encoded = record.encode(base())
  let corrupt = [
    string.replace(encoded, "\"run-01-3-1\"", "\"run-01-3\""),
    string.replace(encoded, "\"run-01-3-2\"", "\"run-01\""),
    string.replace(encoded, "\"run-01-3-2\"", "\"run-01-3-x\""),
    string.replace(encoded, "\"run\":\"run-01\"", "\"run\":\"run-01-3\""),
  ]
  list.each(corrupt, fn(text) {
    let assert Error(record.Corrupt(detail)) = record.decode(text)
    detail |> should.not_equal("")
  })
}

pub fn a_record_continues_only_under_its_agent_and_tools_test() {
  let assert Ok(weather_only) = registry.new([apps.weather_tool()])
  let waiting =
    controller.State(
      ..base(),
      agent: run.DefinitionId("desk", 3),
      phase: controller.Acting(2, [
        action("w", run.Queued),
        run.ActionRecord(
          ActionId(2, "t"),
          model.tool_call(
            id: "t",
            name: "transfer_funds",
            arguments_json: "{\"to\":\"bob\",\"amount\":10}",
          ),
          run.AwaitingApproval(Requirement("transfer", 1), 1, None),
          [],
          None,
          0,
          None,
          None,
        ),
        run.ActionRecord(
          ActionId(2, "old"),
          call("old", "retired_tool"),
          run.Succeeded("{}", []),
          [],
          None,
          0,
          None,
          None,
        ),
      ]),
    )
  record.check(waiting, run.DefinitionId("desk", 3), weather_only)
  |> should.equal(
    Error([run.ToolNotRegistered(ActionId(2, "t"), "transfer_funds")]),
  )
  record.check(waiting, run.DefinitionId("desk", 4), weather_only)
  |> should.equal(
    Error([
      run.OtherAgent(run.DefinitionId("desk", 3)),
      run.ToolNotRegistered(ActionId(2, "t"), "transfer_funds"),
    ]),
  )
  let assert Ok(both) =
    registry.new([apps.weather_tool(), apps.transfer_tool()])
  record.check(waiting, run.DefinitionId("desk", 3), both)
  |> should.equal(Ok(waiting))
}

/// A child cancelled before it started is its own phase. A version 2
/// record stored it as an ended, cancelled run with no transcript, and is
/// read as never started; a run's end is otherwise never inferred from its
/// transcript.
pub fn a_child_that_never_started_is_explicit_test() {
  let base = base()
  let tombstone =
    controller.State(
      ..base,
      transcript: [],
      initial_message_count: 0,
      history: [],
      phase: controller.Ended(run.Cancelled),
    )
  let version_2 =
    record.encode(tombstone)
    |> string.replace("\"version\":13,", "\"version\":2,")
  let assert Ok(read) = record.decode(version_2)
  read.phase |> should.equal(controller.NeverStarted)
  controller.child_result(read) |> should.equal(Ok(controller.ChildMissing))

  // In the current version the phase says it, not the transcript.
  let assert Ok(current) = record.decode(record.encode(tombstone))
  current.phase |> should.equal(controller.Ended(run.Cancelled))
  controller.child_result(current)
  |> should.equal(Ok(controller.ChildFinished(run.Cancelled, False)))
  controller.status(controller.State(..base, phase: controller.NeverStarted))
  |> should.equal(run.Finished(run.Cancelled))
}

/// The tag `budget_exhausted`, which wraps a budget, is still read.
pub fn a_wrapped_budget_is_still_read_test() {
  let ended =
    controller.State(
      ..base(),
      phase: controller.Ended(run.BudgetExhausted(run.TurnLimit(8))),
    )
  let wrapped =
    record.encode(ended)
    |> string.replace(
      "{\"tag\":\"turn_limit\",\"limit\":8}",
      "{\"tag\":\"budget_exhausted\",\"budget\":{\"tag\":\"turn_limit\",\"limit\":8}}",
    )
  wrapped |> string.contains("budget_exhausted") |> should.be_true
  record.decode(wrapped) |> should.equal(Ok(ended))
}

/// An actual pre-v3 decoder, not the current reader with a changed cap,
/// accepts every v2 write shape. Its frozen types retain the old API.
pub fn the_previous_decoder_reads_every_representable_shape_test() {
  let base = base()
  list.each(phases(), fn(phase) {
    let state = case phase {
      controller.NeverStarted ->
        controller.State(
          ..base,
          phase:,
          transcript: [],
          initial_message_count: 0,
        )
      _ -> controller.State(..base, phase:)
    }
    let assert Ok(encoded) = record.encode_as(state, record.V2)
    let assert Ok(legacy) = old_record.decode(encoded)
    legacy.run |> should.equal(state.run)
    legacy.incarnation |> should.equal(state.incarnation)
    record.decode(encoded) |> should.equal(Ok(state))
  })
}

import fabric/support/v2/controller as old_controller
import fabric/support/v2/record as old_record
import fabric/support/v2/run as old_run
import sinal/correlation

pub fn a_version_2_tombstone_keeps_its_old_meaning_test() {
  let tombstone =
    controller.State(
      ..base(),
      phase: controller.NeverStarted,
      transcript: [],
      initial_message_count: 0,
      history: [],
    )
  let assert Ok(encoded) = record.encode_as(tombstone, record.V2)
  let assert Ok(old) = old_record.decode(encoded)
  old.phase |> should.equal(old_controller.Ended(old_run.Cancelled))
  old.transcript |> should.equal([])
  string.contains(encoded, "never_started") |> should.be_false
  record.decode(encoded) |> should.equal(Ok(tombstone))
  old_record.decode(record.encode(tombstone))
  |> should.equal(Error(old_record.UnsupportedVersion(13)))
}

pub fn a_version_2_write_never_discards_or_reinterprets_a_transcript_test() {
  let cancelled =
    controller.State(
      ..base(),
      phase: controller.Ended(run.Cancelled),
      transcript: [],
      initial_message_count: 0,
    )
  let inconsistent = controller.State(..base(), phase: controller.NeverStarted)
  list.each([cancelled, inconsistent], fn(state) {
    let assert Error(record.Unrepresentable(2, _)) =
      record.encode_as(state, record.V2)
    case state.phase {
      controller.NeverStarted -> {
        record.encode_as(state, record.V3) |> should.be_error
        Nil
      }
      _ -> {
        record.encode_as(state, record.V3) |> should.be_ok
        Nil
      }
    }
  })
}

pub fn terminal_child_settlement_is_versioned_and_requires_its_parent_link_test() {
  let settled =
    run.ActionRecord(
      ..action("child", run.ChildSettled(run.Cancelled)),
      child: Some(support.id("run-01-3-1")),
    )
  let state =
    controller.State(
      ..base(),
      history: [settled],
      phase: controller.Ended(run.Cancelled),
    )
  record.decode(record.encode(state)) |> should.equal(Ok(state))
  list.each(
    [#(2, record.V2), #(3, record.V3), #(4, record.V4), #(5, record.V5)],
    fn(target) {
      let assert Error(record.Unrepresentable(found, _)) =
        record.encode_as(state, target.1)
      found |> should.equal(target.0)
    },
  )
  let legacy =
    record.encode(state) |> string.replace("\"version\":13", "\"version\":5")
  let assert Error(record.Corrupt(_)) = record.decode(legacy)
  list.each(
    [
      controller.State(..state, phase: controller.Acting(2, [])),
      controller.State(..state, phase: controller.NeverStarted),
      controller.State(..state, history: [
        run.ActionRecord(..settled, child: None),
      ]),
    ],
    fn(invalid) {
      let assert Error(record.Corrupt(_)) =
        record.decode(record.encode(invalid))
    },
  )
}

/// Version 9 names a delegation's child by its derived id, and keeps the
/// numbered ids of delegations started before; earlier writers refuse a
/// derived id, and an earlier version holding one is corrupt.
pub fn derived_child_ids_require_version_9_test() {
  let derived =
    run.ActionRecord(
      ..action("d", run.Delegated),
      child: Some(
        support.id(controller.derived_child_id("run-01-3", ActionId(1, "d"))),
      ),
    )
  let numbered =
    run.ActionRecord(
      ..action("n", run.Delegated),
      child: Some(support.id("run-01-3-1")),
    )
  let state =
    controller.State(..base(), phase: controller.Acting(1, [numbered, derived]))
  record.decode(record.encode(state)) |> should.equal(Ok(state))
  let assert Error(record.Unrepresentable(8, _)) =
    record.encode_as(state, record.V8)
  let assert Ok(_) =
    record.encode_as(
      controller.State(..state, phase: controller.Acting(1, [numbered])),
      record.V8,
    )
  let assert Error(record.Corrupt(_)) =
    record.decode(
      record.encode(state) |> string.replace("\"version\":13", "\"version\":8"),
    )
  // A child id derived for another action is not this delegation's child.
  let misnamed =
    run.ActionRecord(
      ..derived,
      child: Some(
        support.id(controller.derived_child_id("run-01-3", ActionId(2, "d"))),
      ),
    )
  let assert Error(record.Corrupt(_)) =
    record.decode(record.encode(
      controller.State(..state, phase: controller.Acting(1, [misnamed])),
    ))
}

/// The thought total is stored as an optional key of `usage`: written when
/// the run has one, absent otherwise, so a record written before the key
/// existed reads as a run whose thoughts were never reported.
pub fn the_thought_total_is_an_optional_key_of_usage_test() {
  let without = base()
  let encoded = record.encode(without)
  string.contains(encoded, "thought_tokens") |> should.be_false
  record.decode(encoded) |> should.equal(Ok(without))

  let thinking =
    controller.State(
      ..without,
      usage: run.TokenUsage(120, 40, 1, Some(25), None, None),
    )
  let encoded = record.encode(thinking)
  string.contains(encoded, "\"thought_tokens\":25") |> should.be_true
  record.decode(encoded) |> should.equal(Ok(thinking))

  list.each([record.V2, record.V9], fn(writer) {
    let assert Ok(older) = record.encode_as(thinking, writer)
    string.contains(older, "\"thought_tokens\":25") |> should.be_true
    record.decode(older) |> should.equal(Ok(thinking))
  })

  // A reader from before the key existed ignores it and keeps the rest.
  let assert Ok(for_old_reader) = record.encode_as(thinking, record.V2)
  let assert Ok(old) = old_record.decode(for_old_reader)
  old.usage |> should.equal(old_run.TokenUsage(120, 40, 1))
}

fn reply(turn: Int, usage: option.Option(model.Usage)) -> run.ModelCall {
  run.CallReplied(turn:, usage:, duration: duration.milliseconds(turn * 10))
}

/// A run whose record holds its three replies. Their usage adds up to the
/// run's totals: 120 input and 40 output tokens, 12 thought tokens and
/// one reply that reported nothing.
fn replied() -> State {
  controller.State(
    ..base(),
    turns_used: 4,
    usage: run.TokenUsage(120, 40, 1, Some(12), None, None),
    model_calls: run.AllKept([
      run.CallReplied(
        turn: 1,
        usage: Some(model.Usage(100, 30, Some(12), None, None)),
        duration: duration.milliseconds(1250),
      ),
      run.CallReplied(
        turn: 2,
        usage: Some(model.Usage(20, 10, None, None, None)),
        duration: duration.milliseconds(0),
      ),
      run.CallReplied(turn: 4, usage: None, duration: duration.milliseconds(7)),
    ]),
  )
}

/// What a release that kept no replies writes after reading `encoded`: the
/// same record without the key it ignores, which every writer puts last.
fn rewritten_by_an_older_release(encoded: String) -> String {
  let assert Ok(#(before, _)) = string.split_once(encoded, ",\"replies\":")
  before <> "}"
}

/// Every write stores the replies under `replies`, tagged with whether the
/// record holds them all. Every writer version keeps them, and a reader from
/// before the key existed ignores them and keeps the rest.
pub fn replies_are_stored_in_every_record_test() {
  let replied = replied()
  let encoded = record.encode(replied)
  string.contains(
    encoded,
    "\"replies\":{\"tag\":\"every\",\"replies\":[{\"turn\":1,"
      <> "\"usage\":{\"input_tokens\":100,\"output_tokens\":30,"
      <> "\"thought_tokens\":12},\"duration_ms\":1250},",
  )
  |> should.be_true
  record.decode(encoded) |> should.equal(Ok(replied))
  controller.snapshot(record_state(encoded)).model_calls
  |> should.equal(replied.model_calls)

  let none = controller.State(..replied, model_calls: run.SomeLost([]))
  let encoded = record.encode(none)
  string.contains(encoded, "\"replies\":{\"tag\":\"missing\",\"kept\":[]}")
  |> should.be_true
  record.decode(encoded) |> should.equal(Ok(none))

  list.each([record.V2, record.V9], fn(writer) {
    let assert Ok(older) = record.encode_as(replied, writer)
    record.decode(older) |> should.equal(Ok(replied))
  })

  let assert Ok(for_old_reader) = record.encode_as(replied, record.V2)
  let assert Ok(old) = old_record.decode(for_old_reader)
  old.usage |> should.equal(old_run.TokenUsage(120, 40, 1))
  old.turns_used |> should.equal(4)
}

/// A record without the key was last written by a release that kept no
/// replies, so its replies are missing, not none: it still carries the
/// totals of replies it does not list. Only a run that has started no model
/// attempt had no reply to lose.
pub fn a_record_without_replies_reads_as_missing_them_test() {
  let stored_earlier = rewritten_by_an_older_release(record.encode(replied()))
  string.contains(stored_earlier, "\"replies\"") |> should.be_false
  let read = record_state(stored_earlier)
  read.model_calls |> should.equal(run.SomeLost([]))
  read.usage |> should.equal(run.TokenUsage(120, 40, 1, Some(12), None, None))
  read.turns_used |> should.equal(4)

  let not_called =
    controller.State(
      ..base(),
      turns_used: 0,
      usage: run.TokenUsage(0, 0, 0, None, None, None),
      model_calls: run.AllKept([]),
    )
  record.decode(rewritten_by_an_older_release(record.encode(not_called)))
  |> should.equal(Ok(not_called))
}

/// During a rolling deployment a node on a release that kept no replies
/// writes the record between two writes of this one. The replies recorded
/// before its write are gone and those after it are kept, and no later
/// write, by either release, makes the record read as holding every reply.
pub fn a_record_that_lost_replies_never_reads_as_holding_them_all_test() {
  let lost =
    record_state(rewritten_by_an_older_release(record.encode(replied())))
  let late = reply(5, Some(model.Usage(1, 1, None, None, None)))
  let appended =
    controller.State(
      ..lost,
      turns_used: 5,
      usage: run.TokenUsage(121, 41, 1, Some(12), None, None),
      model_calls: run.SomeLost([late]),
    )
  let encoded = record.encode(appended)
  record.decode(encoded) |> should.equal(Ok(appended))
  controller.snapshot(appended).model_calls
  |> should.equal(run.SomeLost(kept: [late]))

  record_state(rewritten_by_an_older_release(encoded)).model_calls
  |> should.equal(run.SomeLost([]))
}

/// An unknown tag is not read as either case.
pub fn replies_with_an_unknown_tag_are_corrupt_test() {
  let encoded =
    record.encode(replied())
    |> string.replace("\"tag\":\"every\"", "\"tag\":\"some\"")
  let assert Error(record.Corrupt(_)) = record.decode(encoded)
}

/// What reading a record of `replied()` with `replies` in place of its own
/// reports.
fn read_with(model_calls: run.ModelCalls) -> Result(State, record.DecodeError) {
  record.decode(record.encode(controller.State(..replied(), model_calls:)))
}

fn timed(
  turn: Int,
  usage: option.Option(model.Usage),
  milliseconds: Int,
) -> run.ModelCall {
  run.CallReplied(turn:, usage:, duration: duration.milliseconds(milliseconds))
}

/// A stored reply cannot have taken negative time or report negative
/// tokens.
pub fn a_reply_with_a_negative_duration_or_token_count_is_corrupt_test() {
  read_with(run.SomeLost([timed(1, None, -1)]))
  |> should.equal(Error(record.Corrupt("a reply has a negative duration")))
  list.each(
    [
      model.Usage(-1, 0, None, None, None),
      model.Usage(0, -1, None, None, None),
      model.Usage(0, 0, Some(-1), None, None),
    ],
    fn(usage) {
      read_with(run.SomeLost([timed(1, Some(usage), 0)]))
      |> should.equal(
        Error(record.Corrupt("a reply reports a negative token count")),
      )
    },
  )
}

/// A stored reply cannot report more cached input than input: its cache
/// reads and writes are parts of its input.
pub fn a_reply_with_more_cached_input_than_input_is_corrupt_test() {
  list.each(
    [
      model.Usage(10, 0, None, Some(11), None),
      model.Usage(10, 0, None, None, Some(11)),
      model.Usage(10, 0, None, Some(6), Some(5)),
    ],
    fn(usage) {
      read_with(run.SomeLost([timed(1, Some(usage), 0)]))
      |> should.equal(
        Error(record.Corrupt("a reply reports more cached input than input")),
      )
    },
  )
  let assert Ok(_) =
    read_with(
      run.SomeLost([
        timed(1, Some(model.Usage(10, 0, None, Some(6), Some(4))), 0),
      ]),
    )
}

/// A failed call is stored with a mark that an earlier release ignores: it
/// reads the call as a reply, and its totals still add up.
pub fn a_failed_call_is_stored_with_its_mark_test() -> Nil {
  let assert run.AllKept([
    first,
    run.CallReplied(turn:, usage: Some(usage), duration:),
    third,
  ]) = replied().model_calls
  let failed = run.CallFailed(turn:, usage:, duration:)
  let state =
    controller.State(
      ..replied(),
      model_calls: run.AllKept([first, failed, third]),
    )
  let encoded = record.encode(state)
  record.decode(encoded) |> should.equal(Ok(state))
  let mark = ",\"failed\":true"
  let assert [_, _] = string.split(encoded, mark)
  record.decode(string.replace(encoded, mark, ""))
  |> should.equal(Ok(replied()))
}

/// Only a call that reported tokens is kept when it failed.
pub fn a_failed_call_without_usage_is_corrupt_test() -> Nil {
  let usage = model.Usage(20, 10, None, None, None)
  let failed = run.CallFailed(1, usage, duration.milliseconds(5))
  let stored =
    record.encode(
      controller.State(..replied(), model_calls: run.SomeLost([failed])),
    )
  let counts =
    "{\"input_tokens\":20,\"output_tokens\":10,\"thought_tokens\":null}"
  let assert [before, after] = string.split(stored, counts)
  let assert Error(record.Corrupt(detail)) =
    record.decode(before <> "null" <> after)
  assert string.contains(detail, "usage of a failed call")
}

/// Each reply answers its own attempt of the run: the turns rise from 1
/// and none is beyond the turns the run has used. The check applies to
/// kept replies as to every reply.
pub fn replies_out_of_order_repeated_or_beyond_the_turns_used_are_corrupt_test() {
  let order =
    Error(record.Corrupt(
      "replies must answer different turns, in order, from turn 1",
    ))
  read_with(run.SomeLost([timed(2, None, 0), timed(1, None, 0)]))
  |> should.equal(order)
  read_with(run.SomeLost([timed(2, None, 0), timed(2, None, 0)]))
  |> should.equal(order)
  read_with(run.SomeLost([timed(0, None, 0)])) |> should.equal(order)
  // `replied()` has used four turns.
  let assert Ok(_) = read_with(run.SomeLost([timed(4, None, 0)]))
  read_with(run.SomeLost([timed(5, None, 0)]))
  |> should.equal(
    Error(record.Corrupt("a reply answers a turn the run has not used")),
  )
}

/// A record that says it holds every reply holds the replies its totals
/// were summed from. One that lists fewer, or other figures, contradicts
/// itself; kept replies are only a part and are not held to the totals.
pub fn every_reply_adds_up_to_the_runs_usage_test() {
  let assert run.AllKept([first, second, third]) = replied().model_calls
  let adds_up =
    Error(record.Corrupt(
      "the usage of every reply must add up to the run's usage",
    ))
  read_with(run.AllKept([first, third])) |> should.equal(adds_up)
  read_with(run.AllKept([first, second])) |> should.equal(adds_up)
  read_with(
    run.AllKept([
      first,
      second,
      timed(4, Some(model.Usage(0, 0, None, None, None)), 7),
    ]),
  )
  |> should.equal(adds_up)
  let assert Ok(_) = read_with(run.AllKept([first, second, third]))
  let assert Ok(_) = read_with(run.SomeLost([first, third]))
}

/// A finished root run with two replies, as this release stores it, with
/// the write token `w`. `integrations/fabric_postgres` stores the same text
/// in its round-trip test (`record_test.gleam` there), because it builds
/// against the published core and cannot encode a record of this one.
const stored_with_replies =
  "{\"format\":\"fabric.run\",\"version\":13,\"write\":\"w\",\"run\":\"run-01\",\"agent\":{\"name\":\"desk\",\"version\":3},\"incarnation\":1,\"parent\":null,\"depth\":0,\"limits\":{\"max_turns\":8,\"token_budget\":20000,\"max_children\":3,\"max_depth\":2},\"turns_used\":2,\"usage\":{\"input_tokens\":12,\"output_tokens\":4,\"unreported_replies\":1,\"thought_tokens\":1},\"transcript\":[{\"tag\":\"user\",\"text\":\"go\"}],\"history\":[],\"approvals_issued\":0,\"phase\":{\"tag\":\"ended\",\"outcome\":{\"tag\":\"completed\",\"text\":\"done\"}},\"initial_message_count\":1,\"family_budget\":null,\"replies\":{\"tag\":\"every\",\"replies\":[{\"turn\":1,\"usage\":{\"input_tokens\":12,\"output_tokens\":4,\"thought_tokens\":1},\"duration_ms\":1250},{\"turn\":2,\"usage\":null,\"duration_ms\":7}]}}"

/// `encoded` with its random write token replaced by `w`.
fn with_fixed_write_token(encoded: String) -> String {
  let assert Ok(#(before, rest)) = string.split_once(encoded, "\"write\":\"")
  let assert Ok(#(_token, after)) = string.split_once(rest, "\"")
  before <> "\"write\":\"w\"" <> after
}

/// The stored text of a run with replies is exactly what this release
/// writes and reads back, so a backend that returns it byte for byte
/// returns the run's replies.
pub fn the_stored_record_with_replies_is_what_this_release_writes_test() {
  let state =
    controller.State(
      ..base(),
      run: "run-01",
      incarnation: 1,
      approvals_issued: 0,
      parent: None,
      depth: 0,
      root: "run-01",
      correlation: correlation.from_key("run-01"),
      turns_used: 2,
      usage: run.TokenUsage(12, 4, 1, Some(1), None, None),
      model_calls: run.AllKept([
        timed(1, Some(model.Usage(12, 4, Some(1), None, None)), 1250),
        timed(2, None, 7),
      ]),
      transcript: [model.UserMessage("go")],
      history: [],
      phase: controller.Ended(run.Completed("done")),
    )
  with_fixed_write_token(record.encode(state))
  |> should.equal(stored_with_replies)
  record.decode(stored_with_replies) |> should.equal(Ok(state))
}

fn record_state(encoded: String) -> State {
  let assert Ok(state) = record.decode(encoded)
  state
}

/// Original input that carries the stubs and condensations of an earlier
/// run's view is version 11: earlier writers refuse it and earlier versions
/// read it as corrupt.
pub fn view_history_requires_version_11_test() {
  let retained = fn(exchange, tokens) {
    model.Retained(
      run: support.id("run-earlier"),
      exchange:,
      result: 1,
      tokens:,
    )
  }
  let state =
    controller.State(..base(), initial_message_count: 6, transcript: [
      model.UserMessage("first"),
      model.AssistantMessage(model.AssistantTurn(
        "",
        [call("a", "lookup_weather")],
        None,
      )),
      model.ElidedResultMessage("a", retained(1, 40)),
      model.AssistantMessage(model.AssistantTurn(
        "",
        [call("c", "view_condense")],
        None,
      )),
      model.CondensedMessage("c", "read b", [retained(2, 7), retained(3, 0)]),
      model.UserMessage("pay bob\nplease"),
      model.AssistantMessage(model.AssistantTurn(
        "thinking",
        [call("b", "transfer_funds")],
        None,
      )),
    ])
  let encoded = record.encode(state)
  string.contains(encoded, "\"tag\":\"elided_result\"") |> should.be_true
  record.decode(encoded) |> should.equal(Ok(state))
  let assert Ok(same) = record.encode_as(state, record.V11)
  record.decode(same) |> should.equal(Ok(state))
  let assert Error(record.Unrepresentable(
    10,
    "the stubs and condensations of a view require version 11",
  )) = record.encode_as(state, record.V10)
  let assert Error(record.Corrupt(_)) =
    record.decode(encoded |> string.replace("\"version\":13", "\"version\":10"))
  // A handle below 1 or a negative size is corrupt.
  let assert Error(record.Corrupt(_)) =
    record.decode(
      encoded |> string.replace("\"exchange\":1,", "\"exchange\":0,"),
    )
  let assert Error(record.Corrupt(_)) =
    record.decode(encoded |> string.replace("\"tokens\":0", "\"tokens\":-1"))
}

/// A reply's status line is recorded from version 12: earlier writers
/// refuse it and earlier versions read it as corrupt.
pub fn status_lines_require_version_12_test() {
  let state =
    controller.State(..base(), initial_message_count: 1, transcript: [
      model.UserMessage("go"),
      model.StatusLine("[status] turn 1 · view ≈3"),
      model.AssistantMessage(model.AssistantTurn(
        "",
        [call("a", "lookup_weather")],
        None,
      )),
    ])
  let encoded = record.encode(state)
  string.contains(
    encoded,
    "{\"tag\":\"status_line\",\"text\":\"[status] turn 1 · view ≈3\"}",
  )
  |> should.be_true
  record.decode(encoded) |> should.equal(Ok(state))
  let assert Error(record.Unrepresentable(
    11,
    "a recorded status line requires version 12",
  )) = record.encode_as(state, record.V11)
  let assert Error(record.Corrupt(_)) =
    record.decode(encoded |> string.replace("\"version\":13", "\"version\":11"))
  // A version 11 record holds no line and reads as before.
  let assert Ok(eleven) = record.encode_as(base(), record.V11)
  record.decode(eleven) |> should.equal(Ok(base()))
}

/// `base` with a read the body of `d` called from code.
fn with_nested(caller: run.ActionId) -> State {
  controller.State(
    ..base(),
    history: list.append(base().history, [
      run.ActionRecord(
        ..action("d/1", run.Succeeded("{}", [])),
        caller: Some(caller),
      ),
    ]),
  )
}

/// A call from a tool body names its caller from version 11; an earlier
/// writer refuses it, and an earlier record reads as having none.
pub fn a_caller_is_stored_from_version_11_test() {
  let state = with_nested(ActionId(1, "d"))
  let encoded = record.encode(state)
  string.contains(encoded, "\"caller\":{\"turn\":1,\"call_id\":\"d\"}")
  |> should.be_true
  record.decode(encoded) |> should.equal(Ok(state))
  let assert Error(record.Unrepresentable(_, _)) =
    record.encode_as(state, record.V10)
  // A version 10 record carries no caller: the key is not read.
  let as_10 = string.replace(encoded, "\"version\":13,", "\"version\":10,")
  let assert Ok(read) = record.decode(as_10)
  list.all(read.history, fn(action) { action.caller == None })
  |> should.be_true
}

/// A caller names another action of its turn that the model called.
pub fn a_caller_that_is_no_call_of_the_model_in_its_turn_is_corrupt_test() {
  list.each(
    [
      // No such action.
      ActionId(1, "zz"),
      // Itself.
      ActionId(1, "d/1"),
      // Another turn.
      ActionId(2, "a"),
    ],
    fn(caller) {
      let assert Error(record.Corrupt(_)) =
        record.decode(record.encode(with_nested(caller)))
    },
  )
  // A nested action as the caller.
  let nested = with_nested(ActionId(1, "d"))
  let twice =
    controller.State(
      ..nested,
      history: list.append(nested.history, [
        run.ActionRecord(
          ..action("d/1/1", run.Succeeded("{}", [])),
          caller: Some(ActionId(1, "d/1")),
        ),
      ]),
    )
  let assert Error(record.Corrupt(_)) = record.decode(record.encode(twice))
}

fn with_media(state: State) -> State {
  let screen = media.png(<<137, 80, 78, 71, 13, 10, 26, 10>>)
  let report = media.pdf("q3.pdf", <<"%PDF-1.7":utf8>>)
  controller.State(
    ..state,
    transcript: list.map(state.transcript, fn(message) {
      case message {
        model.ToolResultMessage(id, content, _) ->
          model.ToolResultMessage(id, content, [screen, report])
        other -> other
      }
    }),
    history: list.map(state.history, fn(action) {
      case action.state {
        run.Succeeded(content, _) ->
          run.ActionRecord(..action, state: run.Succeeded(content, [screen]))
        _ -> action
      }
    }),
  )
}

/// Version 13 keeps a tool result's media in its action and its
/// transcript message (ADR 0048).
pub fn media_round_trip_in_version_13_test() {
  let state = with_media(base())
  let encoded = record.encode(state)
  string.contains(encoded, "\"media\":[{\"mime_type\":\"image/png\"")
  |> should.be_true
  record.decode(encoded) |> should.equal(Ok(state))
}

/// A result without media writes no key, so it reads as before.
pub fn a_result_without_media_writes_no_key_test() {
  string.contains(record.encode(base()), "\"media\"") |> should.be_false
}

pub fn an_older_writer_refuses_media_test() {
  let assert Ok(writer) = record.writer(12)
  let assert Error(record.Unrepresentable(12, _)) =
    record.encode_as(with_media(base()), writer)
}

pub fn an_older_record_with_media_is_refused_test() {
  let encoded = record.encode(with_media(base()))
  let assert Error(_) =
    record.decode(string.replace(encoded, "\"version\":13", "\"version\":12"))
}

/// Stored media no constructor could have built make the record corrupt.
pub fn malformed_stored_media_is_corrupt_test() {
  let encoded = record.encode(with_media(base()))
  let assert Error(_) =
    record.decode(string.replace(
      encoded,
      "\"data\":\"iVBORw0KGgo=\"",
      "\"data\":\"%%\"",
    ))
}
