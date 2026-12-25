import fabric/graph
import fabric/graph/definition
import fabric/graph/llm
import fabric/graph/operation
import fabric/policy
import fabric/run
import fabric/store
import fabric/support
import fabric/support/codecs
import fabric/support/fake_provider
import fabric/support/restart
import fabric/testing as fabric_testing
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should
import http_gun
import http_gun/config as http_config
import http_gun/testing as http_testing
import json/blueprint/codec
import llm_wire
import llm_wire/message
import llm_wire/testing
import llm_wire/tool

fn decision_codec() -> codec.Codec(Bool) {
  codecs.one_field("approve", codec.bool())
}

fn runtime(
  runs: store.Store,
  fake: fake_provider.Fake,
) -> graph.Runtime(Nil, String, llm.Receipt(Bool)) {
  runtime_with(
    runs,
    decision(fake.client, fake_provider.scripted(fake)),
    fn(_, _) { Ok(policy.Allow) },
  )
}

fn decision(
  client: http_gun.Client,
  settings: llm_wire.Config,
) -> operation.Operation(Nil, String, llm.Receipt(Bool)) {
  llm.decision(
    run.DefinitionId("structured-review", 1),
    input: codec.string(),
    output: decision_codec(),
    name: "review",
    call: fn(_, text) {
      llm.call(
        client: client,
        config: settings,
        request: llm_wire.request("review-model", [llm_wire.user(text)]),
      )
    },
  )
}

/// The (role, content) pairs a scripted request carries.
fn messages(body: String) -> List(#(String, String)) {
  let message = {
    use role <- decode.field("role", decode.string)
    use content <- decode.field("content", decode.string)
    decode.success(#(role, content))
  }
  let assert Ok(messages) =
    json.parse(body, decode.at(["messages"], decode.list(message)))
  messages
}

fn runtime_with(
  runs: store.Store,
  op: operation.Operation(Nil, String, llm.Receipt(Bool)),
  policy: policy.Policy(Nil),
) -> graph.Runtime(Nil, String, llm.Receipt(Bool)) {
  let id = definition.node_id("review")
  let node =
    definition.node(
      id,
      op,
      fn(text) { Ok(text) },
      fn(state, receipt) { Ok(definition.Finish(state, receipt)) },
      [],
    )
  let assert Ok(spec) =
    definition.build(
      definition.new(
        run.DefinitionId("decision-graph", 1),
        entry: id,
        nodes: [node],
        state: codec.string(),
        answer: llm.receipt_codec(decision_codec()),
      )
      |> definition.with_max_activations(1),
    )
  graph.new(spec, runs, fn(_) { Nil }, policy)
  |> graph.with_approvers(fabric_testing.trusting_approvers())
  |> graph.build
  |> should.be_ok
}

pub fn a_structured_decision_retains_native_answer_raw_output_and_usage_test() {
  let raw = "{\"approve\": true}"
  let usage = message.Usage(7, 3, 10, None, None, None)
  let fake =
    fake_provider.start([testing.text(raw) |> testing.with_usage(usage)])
  let runtime = runtime(support.store(), fake)
  let assert Ok(handle) =
    graph.start(
      runtime,
      support.id("decision"),
      "review this",
      correlation: None,
    )
  let assert Ok(_) = graph.await(handle, within: duration.milliseconds(5000))
  let assert Ok(done) = graph.snapshot(handle)
  done.status
  |> should.equal(
    graph.Completed(llm.Receipt(
      "review-model",
      llm.Answer(True, raw),
      Some(usage),
    )),
  )
  let assert [saved] = done.receipts
  codec.decode_json(llm.receipt_codec(decision_codec()), saved.output_json)
  |> should.equal(
    Ok(llm.Receipt("review-model", llm.Answer(True, raw), Some(usage))),
  )
  let assert [sent] = fake_provider.bodies(fake)
  messages(sent) |> should.equal([#("user", "review this")])
  fake_provider.remaining(fake) |> should.equal(0)
  fake_provider.stop(fake)
}

pub fn saved_structured_receipt_is_reused_after_store_process_loss_test() {
  let dir = restart.temp_dir()
  let fake = fake_provider.start([testing.text("{\"approve\":false}")])
  let #(owner, #(runs, handle)) =
    restart.owned(fn() {
      let runs = support.directory(dir)
      let assert Ok(handle) =
        graph.start(
          runtime(runs, fake),
          support.id("saved-decision"),
          "draft",
          correlation: None,
        )
      #(runs, handle)
    })
  let assert Ok(_) = graph.await(handle, within: duration.milliseconds(5000))
  let assert Ok(before) = graph.snapshot(handle)
  let assert graph.Completed(_) = before.status
  restart.crash(owner, runs)
  let restored =
    support.open_graph(
      runtime(support.directory(dir), fake),
      support.id("saved-decision"),
    )
  let assert Ok(_) = graph.recover(restored)
  let assert Ok(after) = graph.snapshot(restored)
  after.status |> should.equal(before.status)
  after.receipts |> should.equal(before.receipts)
  list.length(fake_provider.bodies(fake)) |> should.equal(1)
  fake_provider.stop(fake)
  restart.remove_dir(dir)
}

pub fn policy_approval_precedes_the_provider_request_test() {
  let fake = fake_provider.start([testing.text("{\"approve\":true}")])
  let runtime =
    runtime_with(
      support.store(),
      decision(fake.client, fake_provider.scripted(fake)),
      fn(_, action) {
        support.operation(action)
        |> should.equal(run.DefinitionId("structured-review", 1))
        Ok(policy.RequireApproval(run.Requirement("external-model", 1)))
      },
    )
  let assert Ok(handle) =
    graph.start(
      runtime,
      support.id("approval-decision"),
      "draft",
      correlation: None,
    )
  let assert Ok(waiting) =
    graph.await(handle, within: duration.milliseconds(5000))
  let assert graph.AwaitingApproval(approval) = waiting
  fake_provider.bodies(fake) |> should.equal([])
  graph.approve(
    handle,
    approval,
    proof: support.graph_proof(approval, support.reviewer("reviewer")),
    context: Nil,
  )
  |> should.be_ok
  let assert Ok(done) = graph.await(handle, within: duration.milliseconds(5000))
  let assert graph.Completed(_) = done
  list.length(fake_provider.bodies(fake)) |> should.equal(1)
  fake_provider.stop(fake)
}

pub fn refusal_and_output_limit_are_distinct_from_a_valid_answer_test() {
  let usage = message.Usage(5, 2, 7, None, None, None)
  [
    #(
      testing.refusal("cannot review") |> testing.with_usage(usage),
      llm.Refusal("cannot review"),
      Some(usage),
    ),
    #(
      testing.output_limited("{\"approve\":"),
      llm.OutputLimited("{\"approve\":"),
      None,
    ),
  ]
  |> list.each(fn(example) {
    let fake = fake_provider.start([example.0])
    let assert Ok(handle) =
      graph.start(
        runtime(support.store(), fake),
        support.id("non-answer"),
        "draft",
        correlation: None,
      )
    let assert Ok(_) = graph.await(handle, within: duration.milliseconds(5000))
    let assert Ok(done) = graph.snapshot(handle)
    done.status
    |> should.equal(
      graph.Completed(llm.Receipt("review-model", example.1, example.2)),
    )
    let assert [saved] = done.receipts
    codec.decode_json(llm.receipt_codec(decision_codec()), saved.output_json)
    |> should.equal(Ok(llm.Receipt("review-model", example.1, example.2)))
    fake_provider.stop(fake)
  })
}

/// A provider's content filter is a `Refusal` receipt with the stage and the
/// provider's reason, whether it blocks the prompt or stops the output: the
/// decision completes and is not blocked as an uncertain effect.
pub fn provider_content_filters_are_refusal_receipts_test() {
  let usage = message.Usage(4, 0, 4, None, None, None)
  [
    #(
      testing.prompt_blocked(),
      "Provider content filter blocked the prompt: content_filter",
    ),
    #(
      testing.content_filtered("{\"approve\":"),
      "Provider content filter stopped the output: content_filter",
    ),
  ]
  |> list.each(fn(example) {
    let fake =
      fake_provider.start([
        testing.with_usage(example.0, usage),
        testing.text("{\"approve\":true}"),
      ])
    let assert Ok(handle) =
      graph.start(
        runtime(support.store(), fake),
        support.id("filtered"),
        "draft",
        correlation: None,
      )
    let assert Ok(_) = graph.await(handle, within: duration.milliseconds(5000))
    let assert Ok(done) = graph.snapshot(handle)
    let expected =
      llm.Receipt("review-model", llm.Refusal(example.1), Some(usage))
    done.status |> should.equal(graph.Completed(expected))
    let assert [saved] = done.receipts
    codec.decode_json(llm.receipt_codec(decision_codec()), saved.output_json)
    |> should.equal(Ok(expected))
    fake_provider.remaining(fake) |> should.equal(1)
    fake_provider.stop(fake)
  })
}

pub fn invalid_output_interrupted_transport_and_http_failures_never_route_or_retry_test() {
  [
    #(testing.text("{\"approve\":\"yes\"}"), "Invalid structured output"),
    #(testing.interrupted(testing.text("")), "HTTP failure: Request failed"),
    #(
      testing.http_status(
        message.Custom("scripted"),
        429,
        "private response body",
      ),
      "HTTP status 429",
    ),
  ]
  |> list.each(fn(example) {
    let fake =
      fake_provider.start([example.0, testing.text("{\"approve\":true}")])
    let assert Ok(handle) =
      graph.start(
        runtime(support.store(), fake),
        support.id("invalid-decision"),
        "draft",
        correlation: None,
      )
    let assert Ok(_) = graph.await(handle, within: duration.milliseconds(5000))
    let assert Ok(blocked) = graph.snapshot(handle)
    let assert graph.Blocked(_, graph.EffectUncertain(detail)) = blocked.status
    string.contains(detail, example.1) |> should.be_true
    string.contains(detail, "private response body") |> should.be_false
    blocked.receipts |> should.equal([])
    graph.recover(handle) |> should.be_ok
    list.length(fake_provider.bodies(fake)) |> should.equal(1)
    fake_provider.remaining(fake) |> should.equal(1)
    fake_provider.stop(fake)
  })
}

pub fn tool_catalog_is_rejected_before_network_io_test() {
  let fake = fake_provider.start([testing.text("{\"approve\":true}")])
  let tool =
    tool.new("lookup", "lookup", codecs.one_field("query", codec.string()))
  let op =
    llm.decision(
      run.DefinitionId("structured-review", 1),
      input: codec.string(),
      output: decision_codec(),
      name: "review",
      call: fn(_, text) {
        llm.call(
          client: fake.client,
          config: fake_provider.scripted(fake),
          request: llm_wire.request("review-model", [llm_wire.user(text)])
            |> llm_wire.with_tools([tool]),
        )
      },
    )
  let runtime = runtime_with(support.store(), op, fn(_, _) { Ok(policy.Allow) })
  let assert Ok(handle) =
    graph.start(
      runtime,
      support.id("tools-decision"),
      "draft",
      correlation: None,
    )
  let assert Ok(_) = graph.await(handle, within: duration.milliseconds(5000))
  let assert Ok(done) = graph.snapshot(handle)
  let assert graph.Failed(graph.OperationFailed(detail)) = done.status
  string.contains(detail, "cannot declare tools") |> should.be_true
  done.receipts |> should.equal([])
  fake_provider.bodies(fake) |> should.equal([])
  fake_provider.stop(fake)
}

pub fn preparation_and_proven_unsent_failures_are_definite_test() {
  // Offline playback with no exchanges proves the second request unsent.
  let assert Ok(client) =
    http_testing.playback(http_testing.script([]), http_config.default())
  let invalid =
    llm_wire.with_call_timeout(testing.config(), duration.milliseconds(0))
  [invalid, testing.config()]
  |> list.each(fn(settings) {
    let runtime =
      runtime_with(support.store(), decision(client, settings), fn(_, _) {
        Ok(policy.Allow)
      })
    let assert Ok(handle) =
      graph.start(
        runtime,
        support.id("unsent-decision"),
        "draft",
        correlation: None,
      )
    let assert Ok(_) = graph.await(handle, within: duration.milliseconds(5000))
    let assert Ok(done) = graph.snapshot(handle)
    let assert graph.Failed(graph.OperationFailed(_)) = done.status
    done.receipts |> should.equal([])
  })
  http_gun.stop(client)
}

pub fn receipt_codec_rejects_changed_contracts_corruption_and_mismatched_native_values_test() {
  let codec = llm.receipt_codec(decision_codec())
  let good =
    llm.Receipt(
      "review-model",
      llm.Answer(True, "{\"approve\":true}"),
      Some(message.Usage(2, 1, 3, None, None, None)),
    )
  let assert Ok(saved) = codec.encode_json(codec, good)
  saved
  |> should.equal(
    "{\"format\":\"fabric.graph.llm.v2\",\"model\":\"review-model\","
    <> "\"outcome\":{\"tag\":\"answer\",\"value\":\"{\\\"approve\\\":true}\"},"
    <> "\"usage\":{\"input_tokens\":2,\"output_tokens\":1,\"total_tokens\":3}}",
  )
  codec.decode_json(codec, saved) |> should.equal(Ok(good))
  codec.encode_json(
    codec,
    llm.Receipt(..good, outcome: llm.Answer(False, "{\"approve\":true}")),
  )
  |> should.be_error
  codec.encode_json(codec, llm.Receipt(..good, model: "")) |> should.be_error
  codec.encode_json(
    codec,
    llm.Receipt(..good, usage: Some(message.Usage(-1, 1, 0, None, None, None))),
  )
  |> should.be_error
  codec.decode_json(
    codec,
    string.replace(saved, "fabric.graph.llm.v2", "fabric.graph.llm.v3"),
  )
  |> should.be_error
  codec.decode_json(
    codec,
    string.replace(saved, "\"answer\"", "\"unexpected\""),
  )
  |> should.be_error
  codec.decode_json(
    codec,
    string.replace(saved, "\"input_tokens\":2", "\"input_tokens\":-1"),
  )
  |> should.be_error
  codec.decode_json(
    llm.receipt_codec(codecs.one_field("approve", codec.string())),
    saved,
  )
  |> should.be_error
}

/// Receipts an earlier release stored as `fabric.graph.llm.v1` nested
/// arrays still decode, with the same checks.
pub fn receipt_codec_reads_v1_receipts_test() {
  let codec = llm.receipt_codec(decision_codec())
  let answer =
    "[\"fabric.graph.llm.v1\",[\"review-model\","
    <> "[[\"answer\",\"{\\\"approve\\\":true}\"],[2,[1,3]]]]]"
  codec.decode_json(codec, answer)
  |> should.equal(
    Ok(llm.Receipt(
      "review-model",
      llm.Answer(True, "{\"approve\":true}"),
      Some(message.Usage(2, 1, 3, None, None, None)),
    )),
  )
  codec.decode_json(
    codec,
    "[\"fabric.graph.llm.v1\",[\"review-model\",[[\"refusal\",\"no\"],null]]]",
  )
  |> should.equal(Ok(llm.Receipt("review-model", llm.Refusal("no"), None)))
  codec.decode_json(
    codec,
    "[\"fabric.graph.llm.v1\",[\"review-model\",[[\"output_limited\",\"par\"],null]]]",
  )
  |> should.equal(
    Ok(llm.Receipt("review-model", llm.OutputLimited("par"), None)),
  )
  codec.decode_json(
    codec,
    string.replace(answer, "fabric.graph.llm.v1", "fabric.graph.llm.v2"),
  )
  |> should.be_error
  codec.decode_json(
    codec,
    string.replace(answer, "\"answer\"", "\"unexpected\""),
  )
  |> should.be_error
  codec.decode_json(codec, string.replace(answer, "[2,[1,3]]", "[-1,[1,3]]"))
  |> should.be_error
  codec.decode_json(codec, string.replace(answer, "true", "false"))
  |> should.equal(
    Ok(llm.Receipt(
      "review-model",
      llm.Answer(False, "{\"approve\":false}"),
      Some(message.Usage(2, 1, 3, None, None, None)),
    )),
  )
  codec.decode_json(
    llm.receipt_codec(codecs.one_field("approve", codec.string())),
    answer,
  )
  |> should.be_error
}

pub fn openai_projection_uses_the_output_schema_and_preserves_actual_sse_usage_test() {
  let fake =
    fake_provider.start([
      testing.text("{\"approve\":true}")
      |> testing.with_usage(message.Usage(10, 4, 14, None, None, None))
      |> testing.events_for(message.OpenAI, _),
    ])
  let runtime =
    runtime_with(
      support.store(),
      decision(fake.client, fake_provider.openai(fake)),
      fn(_, _) { Ok(policy.Allow) },
    )
  let assert Ok(handle) =
    graph.start(
      runtime,
      support.id("openai-decision"),
      "draft",
      correlation: None,
    )
  let assert Ok(done) = graph.await(handle, within: duration.milliseconds(5000))
  done
  |> should.equal(
    graph.Completed(llm.Receipt(
      "review-model",
      llm.Answer(True, "{\"approve\":true}"),
      Some(message.Usage(10, 4, 14, None, None, None)),
    )),
  )
  let assert [sent] = fake_provider.bodies(fake)
  string.contains(sent, "json_schema") |> should.be_true
  string.contains(sent, "\"approve\"") |> should.be_true
  string.contains(sent, "fabric.graph.llm") |> should.be_false
  fake_provider.stop(fake)
}

@external(erlang, "fabric_copy_ffi", "flat_bytes")
fn flat_bytes(term: a) -> Int

@external(erlang, "fabric_copy_ffi", "crossing")
fn crossing(body: fn() -> a) -> #(a, Int, Int)

/// What crosses into the graph runner of a one-decision graph whose output
/// is `output`, answered with `answer`: bytes into runners.
fn graph_crossing(output: codec.Codec(a), answer: String) -> Int {
  let fake = fake_provider.start([testing.text(answer)])
  let settings = fake_provider.scripted(fake)
  let id = definition.node_id("review")
  let node =
    definition.node(
      id,
      llm.decision(
        run.DefinitionId("structured-review", 1),
        input: codec.string(),
        output: output,
        name: "review",
        call: fn(_, text) {
          llm.call(
            client: fake.client,
            config: settings,
            request: llm_wire.request("review-model", [llm_wire.user(text)]),
          )
        },
      ),
      fn(text) { Ok(text) },
      fn(state, receipt) { Ok(definition.Finish(state, receipt)) },
      [],
    )
  let assert Ok(spec) =
    definition.build(
      definition.new(
        run.DefinitionId("decision-graph", 1),
        entry: id,
        nodes: [node],
        state: codec.string(),
        answer: llm.receipt_codec(output),
      )
      |> definition.with_max_activations(1),
    )
  let assert Ok(runtime) =
    graph.new(spec, support.store(), fn(_) { Nil }, fn(_, _) {
      Ok(policy.Allow)
    })
    |> graph.build
  let #(_, into_runners, _) =
    crossing(fn() {
      let assert Ok(handle) =
        graph.start(runtime, run.new_id(), "review this", correlation: None)
      // A run still working at the deadline would be a partial measure.
      let assert Ok(graph.Completed(_)) =
        graph.await(handle, within: duration.milliseconds(5000))
    })
  fake_provider.stop(fake)
  into_runners
}

/// A receipt's fields are made inside the receipt codec's callbacks, per
/// encode or decode, so the continuations that hold the output codec never
/// cross: the receipt codec holds it once in each callback of a custom
/// codec (encode, decode, native decode). A graph runner receives the
/// graph's work once, and what crosses grows with the output codec by a
/// fixed factor, whatever its nesting: the copies each compiled node's
/// callbacks and the work hold (`issues/agent-copy-cost/issues/02`). A
/// receipt that held its fields would hold the output codec in more of
/// them and break both bounds.
pub fn an_llm_decision_crosses_with_its_output_codec_a_fixed_number_of_times_test() {
  let small = decision_codec()
  // Each layer holds the codec it is given. A codec made by a function
  // without arguments would hold nothing, and so copy smaller than `small`.
  let nested =
    list.repeat("inner", 8)
    |> list.fold(small, fn(child, name) { codecs.one_field(name, child) })
  let grown = flat_bytes(nested) - flat_bytes(small)
  { grown > flat_bytes(small) } |> should.be_true

  { flat_bytes(llm.receipt_codec(nested)) <= 3 * flat_bytes(nested) + 1024 }
  |> should.be_true

  let base = graph_crossing(small, "{\"approve\": true}")
  let answer =
    string.repeat("{\"inner\": ", 8)
    <> "{\"approve\": true}"
    <> string.repeat("}", 8)
  let crossed = graph_crossing(nested, answer)
  { crossed - base <= 36 * grown } |> should.be_true
}

/// A provider stop reason llm_wire does not recognize fails a structured
/// decision as a definite failure naming the reason: the call ended, its
/// partial text is not an answer, and nothing is left uncertain.
pub fn an_unrecognized_stop_fails_the_decision_test() {
  let fake =
    fake_provider.start([testing.unrecognized_stop("pause_turn", "{\"ap")])
  let assert Ok(handle) =
    graph.start(
      runtime(support.store(), fake),
      support.id("unrecognized-stop"),
      "draft",
      correlation: None,
    )
  let assert Ok(_) = graph.await(handle, within: duration.milliseconds(5000))
  let assert Ok(done) = graph.snapshot(handle)
  let assert graph.Failed(graph.OperationFailed(detail)) = done.status
  string.contains(detail, "pause_turn") |> should.be_true
  done.receipts |> should.equal([])
  fake_provider.stop(fake)
}
