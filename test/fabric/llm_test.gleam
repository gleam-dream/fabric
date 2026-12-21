//// The llm_wire adapter over a caller-owned HTTP Gun client and a loopback
//// fake provider: llm_wire's scripted replies, lowered into OpenAI
//// Responses and Anthropic SSE by `testing.events_for` and routed through
//// real provider configurations. No external service is contacted.

import fabric
import fabric/agent
import fabric/input
import fabric/llm
import fabric/model
import fabric/policy
import fabric/run
import fabric/support
import fabric/support/apps
import fabric/support/fake_provider
import fabric/support/scripted
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should
import http_gun/telemetry as http_telemetry
import llm_wire
import llm_wire/message
import llm_wire/testing
import sinal
import sinal/correlation

/// A model whose OpenAI requests the fake provider answers.
fn openai_model(fake: fake_provider.Fake) -> model.Model {
  llm.model(fake.client, fake_provider.openai(fake), model_id())
}

/// A model whose scripted requests the fake provider answers.
fn scripted_model(fake: fake_provider.Fake) -> model.Model {
  llm.model(fake.client, fake_provider.scripted(fake), model_id())
}

fn model_id() -> String {
  "gpt-scripted"
}

/// The `input` items of a Responses request, as (type, call id or role).
fn input_items(body: String) -> List(#(String, String)) {
  let item = {
    use kind <- decode.optional_field("type", "message", decode.string)
    use call_id <- decode.optional_field("call_id", "", decode.string)
    use role <- decode.optional_field("role", "", decode.string)
    decode.success(
      #(kind, case call_id {
        "" -> role
        _ -> call_id
      }),
    )
  }
  let assert Ok(items) =
    json.parse(body, decode.at(["input"], decode.list(item)))
  items
}

fn function_output(body: String, call_id: String) -> String {
  let item = {
    use kind <- decode.optional_field("type", "", decode.string)
    use id <- decode.optional_field("call_id", "", decode.string)
    use output <- decode.optional_field("output", "", decode.string)
    decode.success(#(kind, id, output))
  }
  let assert Ok(items) =
    json.parse(body, decode.at(["input"], decode.list(item)))
  let assert [#(_, _, output), ..] =
    items
    |> list.filter(fn(i) { i.0 == "function_call_output" && i.1 == call_id })
  output
}

pub fn two_tool_calls_round_trip_through_llm_wire_test() {
  let fake =
    fake_provider.start([
      testing.tool_calls("", [
        testing.tool_call("call_a", "lookup_weather", "{\"city\":\"Paris\"}"),
        testing.tool_call(
          "call_b",
          "transfer_funds",
          "{\"to\":\"bob\",\"amount\":10}",
        ),
      ])
        |> testing.with_usage(message.Usage(11, 7, 18, None, None, None))
        |> testing.events_for(message.OpenAI, _),
      testing.text("Sunny in Paris; bob is paid.")
        |> testing.with_usage(message.Usage(30, 9, 39, None, None, None))
        |> testing.events_for(message.OpenAI, _),
    ])
  let agent =
    agent.new(
      "agent",
      openai_model(fake),
      [apps.weather_tool(), apps.transfer_tool()],
      policy.always_allow(),
    )
    |> agent.with_system_prompt("You are a careful assistant.")
    |> agent.with_token_budget(1000)
    |> support.agent
  let assert Ok(run) =
    fabric.start(
      support.store(),
      agent,
      id: run.new_id(),
      context: Nil,
      prompt: "weather, then pay bob",
      correlation: None,
    )
  fabric.await(run, within: duration.milliseconds(10_000))
  |> should.equal(
    Ok(run.Finished(run.Completed("Sunny in Paris; bob is paid."))),
  )

  let assert Ok(snapshot) = fabric.snapshot(run)
  snapshot.usage |> should.equal(run.TokenUsage(41, 16, 0, None, None, None))
  let assert [
    _,
    model.AssistantMessage(model.AssistantTurn("", [first, second], _)),
    ..
  ] = snapshot.transcript
  #(first.id, first.name, first.provider_id)
  |> should.equal(#("call_a", "lookup_weather", Some("call_a")))
  #(second.id, second.name) |> should.equal(#("call_b", "transfer_funds"))

  // The second request replays the whole transcript, results in call order.
  let assert [first_request, second_request] = fake_provider.bodies(fake)
  input_items(first_request)
  |> should.equal([#("message", "system"), #("message", "user")])
  input_items(second_request)
  |> should.equal([
    #("message", "system"),
    #("message", "user"),
    #("function_call", "call_a"),
    #("function_call", "call_b"),
    #("function_call_output", "call_a"),
    #("function_call_output", "call_b"),
  ])
  function_output(second_request, "call_a")
  |> should.equal("{\"summary\":\"sunny\"}")
  function_output(second_request, "call_b")
  |> should.equal("{\"receipt\":\"r-bob\"}")
  fake_provider.stop(fake)
}

pub fn unsupported_or_corrupt_stored_adapter_data_stops_before_provider_io_test() {
  list.each(
    [
      model.ProviderData("future.format", "{}"),
      model.ProviderData("llm_wire.turn.v1", "{"),
      model.ProviderData(
        "llm_wire.turn.v1",
        "{\"provider\":{\"kind\":\"unknown\"},\"response_id\":null,\"provider_data\":null,\"issues\":[]}",
      ),
    ],
    fn(data) {
      let policy = fn(_: Nil, _: policy.Action) {
        Ok(policy.RequireApproval(run.Requirement("review", 1)))
      }
      let calls = [scripted.call("w", "lookup_weather", "{\"city\":\"Paris\"}")]
      let original =
        agent.new(
          "metadata",
          scripted.model(fn(_) {
            model.ToolRequest(model.AssistantTurn("", calls, Some(data)), None)
          }),
          [apps.weather_tool()],
          policy,
        )
        |> support.agent
      let runs = support.store()
      let assert Ok(started) =
        fabric.start(
          runs,
          original,
          id: run.new_id(),
          context: Nil,
          prompt: "weather",
          correlation: None,
        )
      let assert Ok(run.Suspended([pending], [])) =
        fabric.await(started, within: duration.milliseconds(5000))
      let fake =
        fake_provider.start([
          testing.events_for(message.OpenAI, testing.text("unused")),
        ])
      let resumed_agent =
        agent.new("metadata", openai_model(fake), [apps.weather_tool()], policy)
        |> support.agent
      let assert Ok(opened) =
        fabric.open(runs, resumed_agent, Nil, fabric.id(started))
      let assert Ok(_) =
        fabric.approve(
          opened,
          pending.reference,
          proof: support.proof(pending.reference, support.reviewer("reviewer")),
          context: Nil,
        )
      let assert Ok(run.Finished(run.Failed(run.ModelFailed(error)))) =
        fabric.await(opened, within: duration.milliseconds(5000))
      model.is_retryable(error) |> should.be_false
      fake_provider.bodies(fake) |> should.equal([])
      fake_provider.remaining(fake) |> should.equal(1)
      fake_provider.stop(fake)
    },
  )
}

/// llm_wire reports invalid calls instead of failing the turn, so Fabric's
/// registry gives the model per-call feedback: invalid arguments and an
/// unknown tool are answered, and the model continues.
pub fn invalid_calls_through_llm_wire_get_per_call_feedback_test() {
  let fake =
    fake_provider.start([
      testing.tool_calls("", [
        testing.tool_call("call_a", "lookup_weather", "{\"town\":\"Paris\"}"),
        testing.tool_call("call_b", "ghost", "{}"),
      ]),
      testing.text("I will ask properly."),
    ])
  let agent =
    agent.new(
      "agent",
      scripted_model(fake),
      [apps.weather_tool()],
      policy.always_allow(),
    )
    |> support.agent
  let assert Ok(run) =
    fabric.start(
      support.store(),
      agent,
      id: run.new_id(),
      context: Nil,
      prompt: "weather",
      correlation: None,
    )
  fabric.await(run, within: duration.milliseconds(10_000))
  |> should.equal(Ok(run.Finished(run.Completed("I will ask properly."))))
  let assert Ok(snapshot) = fabric.snapshot(run)
  let assert [
    run.ActionRecord(state: run.InvalidArguments(_), ..),
    run.ActionRecord(state: run.UnknownTool, ..),
  ] = snapshot.actions
  let assert [_, _, model.ToolResultMessage("call_a", invalid, []), ..] =
    snapshot.transcript
  invalid
  |> string.starts_with("{\"error\":\"invalid_arguments\"")
  |> should.be_true
  // The stored turn keeps llm_wire's replay data; the issues are Fabric's
  // own per-call results, so they are not stored with the turn.
  let assert [
    _,
    model.AssistantMessage(model.AssistantTurn(
      _,
      _,
      Some(model.ProviderData("llm_wire.turn.v1", data)),
    )),
    ..
  ] = snapshot.transcript
  data
  |> should.equal(
    "{\"provider\":{\"kind\":\"custom\",\"name\":\"scripted\"},"
    <> "\"response_id\":null,\"provider_data\":null}",
  )
  let assert [_, continued] = fake_provider.bodies(fake)
  let call_ids = {
    use calls <- decode.optional_field(
      "calls",
      [],
      decode.list(decode.at(["id"], decode.string)),
    )
    decode.success(calls)
  }
  json.parse(continued, decode.at(["messages"], decode.list(call_ids)))
  |> should.equal(Ok([[], ["call_a", "call_b"], [], []]))
  fake_provider.stop(fake)
}

pub fn refusal_and_truncation_through_llm_wire_end_the_run_test() {
  let fake =
    fake_provider.start([
      testing.refusal("not allowed")
        |> testing.with_usage(message.Usage(3, 1, 4, None, None, None)),
      testing.output_limited("partial ans"),
    ])
  let agent =
    agent.new("agent", scripted_model(fake), [], policy.always_allow())
    |> support.agent
  let assert Ok(refused) =
    fabric.start(
      support.store(),
      agent,
      id: run.new_id(),
      context: Nil,
      prompt: "a",
      correlation: None,
    )
  fabric.await(refused, within: duration.milliseconds(10_000))
  |> should.equal(Ok(run.Finished(run.Refused("not allowed"))))
  let assert Ok(snapshot) = fabric.snapshot(refused)
  snapshot.usage |> should.equal(run.TokenUsage(3, 1, 0, None, None, None))
  let assert Ok(limited) =
    fabric.start(
      support.store(),
      agent,
      id: run.new_id(),
      context: Nil,
      prompt: "b",
      correlation: None,
    )
  fabric.await(limited, within: duration.milliseconds(10_000))
  |> should.equal(Ok(run.Finished(run.OutputLimited("partial ans"))))
  fake_provider.stop(fake)
}

/// A provider's content filter ends the run as `run.Refused` with the stage
/// and the provider's own reason, whether it blocks the prompt or stops the
/// output, keeps the reported usage and is not retried.
pub fn provider_content_filters_end_the_run_as_refused_test() {
  let blocked = "Provider content filter blocked the prompt: "
  let stopped = "Provider content filter stopped the output: "
  [
    #(None, testing.prompt_blocked(), blocked <> "content_filter"),
    #(None, testing.content_filtered("Here is"), stopped <> "content_filter"),
    #(Some(message.Google), testing.prompt_blocked(), blocked <> "SAFETY"),
    #(
      Some(message.Google),
      testing.content_filtered("Here is"),
      stopped <> "SAFETY",
    ),
    #(
      Some(message.Anthropic),
      testing.content_filtered("Here is"),
      stopped <> "refusal",
    ),
    #(
      Some(message.OpenAI),
      testing.content_filtered("Here is"),
      stopped <> "content_filter",
    ),
  ]
  |> list.each(fn(example) {
    let #(provider, reply, reason) = example
    let reply =
      testing.with_usage(reply, message.Usage(3, 1, 4, None, None, None))
    let #(reply, config) = case provider {
      None -> #(reply, fake_provider.scripted)
      Some(provider) -> #(testing.events_for(provider, reply), fn(fake) {
        provider_config(fake, provider)
      })
    }
    let fake = fake_provider.start([reply, testing.text("unused")])
    let agent =
      agent.new(
        "agent",
        llm.model(fake.client, config(fake), model_id()),
        [],
        policy.always_allow(),
      )
      |> support.agent
    let assert Ok(handle) =
      fabric.start(
        support.store(),
        agent,
        id: run.new_id(),
        context: Nil,
        prompt: "a",
        correlation: None,
      )
    fabric.await(handle, within: duration.milliseconds(10_000))
    |> should.equal(Ok(run.Finished(run.Refused(reason))))
    fake_provider.remaining(fake) |> should.equal(1)
    case provider {
      None -> {
        let assert Ok(snapshot) = fabric.snapshot(handle)
        snapshot.usage
        |> should.equal(run.TokenUsage(3, 1, 0, None, None, None))
      }
      Some(_) -> Nil
    }
    fake_provider.stop(fake)
  })
}

fn provider_config(
  fake: fake_provider.Fake,
  provider: message.Provider,
) -> llm_wire.Config {
  case provider {
    message.Anthropic -> fake_provider.anthropic(fake)
    message.Google -> fake_provider.google(fake, "fixture-key")
    _ -> fake_provider.openai(fake)
  }
}

/// A server error is retryable: the run retries after its backoff and the
/// next attempt succeeds. A client error is not retried.
pub fn http_statuses_through_llm_wire_are_classified_for_retry_test() {
  let fake =
    fake_provider.start([
      testing.http_status(message.Custom("scripted"), 503, "busy"),
      testing.text("recovered"),
    ])
  let agent =
    agent.new("agent", scripted_model(fake), [], policy.always_allow())
    |> agent.with_model_retry_delay(duration.milliseconds(0))
    |> support.agent
  let assert Ok(run) =
    fabric.start(
      support.store(),
      agent,
      id: run.new_id(),
      context: Nil,
      prompt: "hi",
      correlation: None,
    )
  fabric.await(run, within: duration.milliseconds(10_000))
  |> should.equal(Ok(run.Finished(run.Completed("recovered"))))
  fake_provider.stop(fake)

  let fake =
    fake_provider.start([
      testing.http_status(message.Custom("scripted"), 400, "bad request"),
    ])
  let agent =
    agent.new("agent", scripted_model(fake), [], policy.always_allow())
    |> support.agent
  let assert Ok(run) =
    fabric.start(
      support.store(),
      agent,
      id: run.new_id(),
      context: Nil,
      prompt: "hi",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Failed(run.ModelFailed(error)))) =
    fabric.await(run, within: duration.milliseconds(10_000))
  model.is_retryable(error) |> should.be_false
  fake_provider.remaining(fake) |> should.equal(0)
  fake_provider.stop(fake)
}

/// Anthropic requires a replayed `tool_use` input to be a JSON object. A
/// call whose arguments were not even JSON is answered with
/// `invalid_arguments`, and the next turn still reaches the model: the
/// arguments are replayed as an object that carries the original text,
/// which the record keeps unchanged.
pub fn unparseable_arguments_replay_to_anthropic_as_an_object_test() {
  let fake =
    fake_provider.start([
      testing.tool_calls("", [
        testing.tool_call("toolu_1", "lookup_weather", "{\"city\": "),
      ])
        |> testing.events_for(message.Anthropic, _),
      testing.events_for(
        message.Anthropic,
        testing.text("I will ask properly."),
      ),
    ])
  let agent =
    agent.new(
      "agent",
      llm.model(fake.client, fake_provider.anthropic(fake), model_id()),
      [apps.weather_tool()],
      policy.always_allow(),
    )
    |> support.agent
  let assert Ok(run) =
    fabric.start(
      support.store(),
      agent,
      id: run.new_id(),
      context: Nil,
      prompt: "weather",
      correlation: None,
    )
  fabric.await(run, within: duration.milliseconds(10_000))
  |> should.equal(Ok(run.Finished(run.Completed("I will ask properly."))))

  let assert Ok(snapshot) = fabric.snapshot(run)
  let assert [run.ActionRecord(call:, state: run.InvalidArguments(_), ..)] =
    snapshot.actions
  call.arguments_json |> should.equal("{\"city\": ")

  let assert [_, second] = fake_provider.bodies(fake)
  let tool_use = {
    use kind <- decode.field("type", decode.string)
    use input <- decode.optional_field(
      "input",
      "",
      decode.at(["unparsed_arguments"], decode.string),
    )
    decode.success(#(kind, input))
  }
  let message = {
    use content <- decode.field(
      "content",
      decode.one_of(decode.list(tool_use), [decode.success([])]),
    )
    decode.success(content)
  }
  let assert Ok(messages) =
    json.parse(second, decode.at(["messages"], decode.list(message)))
  messages
  |> list.flatten
  |> list.filter(fn(block) { block.0 == "tool_use" })
  |> should.equal([#("tool_use", "{\"city\": ")])
  fake_provider.stop(fake)
}

/// OpenAI carries a call's arguments as a string, so a call whose arguments
/// were not JSON replays with the text the model sent, unwrapped.
pub fn unparseable_arguments_replay_to_openai_verbatim_test() {
  let fake =
    fake_provider.start([
      testing.tool_calls("", [
        testing.tool_call("call_a", "lookup_weather", "{\"city\": "),
      ])
        |> testing.events_for(message.OpenAI, _),
      testing.events_for(message.OpenAI, testing.text("I will ask properly.")),
    ])
  let agent =
    agent.new(
      "agent",
      openai_model(fake),
      [apps.weather_tool()],
      policy.always_allow(),
    )
    |> support.agent
  let assert Ok(run) =
    fabric.start(
      support.store(),
      agent,
      id: run.new_id(),
      context: Nil,
      prompt: "weather",
      correlation: None,
    )
  fabric.await(run, within: duration.milliseconds(10_000))
  |> should.equal(Ok(run.Finished(run.Completed("I will ask properly."))))

  let assert [_, second] = fake_provider.bodies(fake)
  let item = {
    use kind <- decode.optional_field("type", "", decode.string)
    use arguments <- decode.optional_field("arguments", "", decode.string)
    decode.success(#(kind, arguments))
  }
  let assert Ok(items) =
    json.parse(second, decode.at(["input"], decode.list(item)))
  items
  |> list.filter(fn(item) { item.0 == "function_call" })
  |> should.equal([#("function_call", "{\"city\": ")])
  fake_provider.stop(fake)
}

/// One agent serves two runs, and each run's model HTTP requests carry that
/// run's correlation: `fabric/llm` tags each turn's client view with it.
pub fn each_runs_model_requests_carry_its_correlation_test() {
  let fake =
    fake_provider.start([testing.text("first"), testing.text("second")])
  let seen = process.new_subject()
  let attachment =
    sinal.observe(http_telemetry.event(), fn(_, metadata) {
      process.send(seen, metadata.correlation)
    })
  let agent =
    agent.new("agent", scripted_model(fake), [], policy.always_allow())
    |> support.agent
  let ticket = fn(name) { correlation.from_key(name) }
  list.each(["ticket-a", "ticket-b"], fn(name) {
    let assert Ok(handle) =
      fabric.start(
        support.store(),
        agent,
        id: run.new_id(),
        context: Nil,
        prompt: name,
        correlation: Some(ticket(name)),
      )
    let assert Ok(run.Finished(run.Completed(_))) =
      fabric.await(handle, within: duration.seconds(10))
    Nil
  })
  let _ = sinal.detach(attachment)
  fake_provider.stop(fake)
  let correlations = drain(seen, [])
  list.is_empty(correlations) |> should.be_false
  list.all(correlations, fn(found) {
    found == Some(ticket("ticket-a")) || found == Some(ticket("ticket-b"))
  })
  |> should.be_true
  list.contains(correlations, Some(ticket("ticket-a"))) |> should.be_true
  list.contains(correlations, Some(ticket("ticket-b"))) |> should.be_true
}

fn drain(
  seen: process.Subject(option.Option(correlation.Correlation)),
  acc: List(option.Option(correlation.Correlation)),
) -> List(option.Option(correlation.Correlation)) {
  case process.receive(seen, 50) {
    Ok(found) -> drain(seen, [found, ..acc])
    Error(Nil) -> acc
  }
}

/// The adapter carries the provider's thought count into the run's usage:
/// `output_tokens` is the provider's output figure, thoughts included, and
/// `thought_tokens` says how much of it was thinking.
pub fn a_reported_thought_count_reaches_the_run_usage_test() {
  let fake =
    fake_provider.start([
      testing.text("Sunny in Paris.")
      |> testing.with_usage(message.Usage(11, 7, 18, Some(4), None, None))
      |> testing.events_for(message.OpenAI, _),
    ])
  let agent =
    agent.new("agent", openai_model(fake), [], policy.always_allow())
    |> support.agent
  let assert Ok(run) =
    fabric.start(
      support.store(),
      agent,
      id: run.new_id(),
      context: Nil,
      prompt: "weather",
      correlation: None,
    )
  fabric.await(run, within: duration.milliseconds(10_000))
  |> should.equal(Ok(run.Finished(run.Completed("Sunny in Paris."))))
  let assert Ok(snapshot) = fabric.snapshot(run)
  snapshot.usage |> should.equal(run.TokenUsage(11, 7, 0, Some(4), None, None))
  fake_provider.stop(fake)
}

/// A provider stop reason llm_wire does not recognize ends the run as a
/// model failure that is not retried, naming the reason: its partial text
/// is not taken as an answer and its partial calls never run.
pub fn an_unrecognized_stop_fails_the_run_without_an_answer_test() {
  let fake =
    fake_provider.start([
      testing.unrecognized_stop("pause_turn", "half an ans"),
    ])
  let agent =
    agent.new("agent", scripted_model(fake), [], policy.always_allow())
    |> support.agent
  let assert Ok(started) =
    fabric.start(
      support.store(),
      agent,
      id: run.new_id(),
      context: Nil,
      prompt: "a",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Failed(run.ModelFailed(error)))) =
    fabric.await(started, within: duration.milliseconds(10_000))
  model.is_retryable(error) |> should.be_false
  model.error_kind(error) |> should.equal(model.InvalidReply)
  string.contains(model.describe_error(error), "pause_turn") |> should.be_true
  fake_provider.remaining(fake) |> should.equal(0)
  fake_provider.stop(fake)
}

/// A model without a view receives carried-over view history as ordinary
/// provider messages: a stub and a condensation as their calls' outputs.
pub fn view_history_reaches_a_provider_as_plain_messages_test() {
  let fake =
    fake_provider.start([
      testing.events_for(message.OpenAI, testing.text("noted")),
    ])
  let agent =
    agent.new(
      "agent",
      openai_model(fake),
      [apps.weather_tool()],
      policy.always_allow(),
    )
    |> support.agent
  let assert Ok(earlier) = run.parse_id("run-earlier")
  let retained = model.Retained(run: earlier, exchange: 1, result: 1, tokens: 5)
  let assert Ok(input) =
    input.new(
      [
        model.UserMessage("first"),
        model.AssistantMessage(model.AssistantTurn(
          "",
          [model.tool_call("call_a", "lookup_weather", "{\"city\":\"Paris\"}")],
          None,
        )),
        model.ElidedResultMessage("call_a", retained),
        model.AssistantMessage(model.AssistantTurn(
          "",
          [
            model.tool_call(
              "call_c",
              "view_condense",
              "{\"from\":\"x1\",\"to\":\"x1\",\"summary\":\"looked up Paris\"}",
            ),
          ],
          None,
        )),
        model.CondensedMessage("call_c", "looked up Paris", [retained]),
      ],
      "and now?",
    )
  let assert Ok(run) =
    fabric.start_with_input(
      support.store(),
      agent,
      id: run.new_id(),
      context: Nil,
      input:,
      correlation: None,
    )
  fabric.await(run, within: duration.milliseconds(10_000))
  |> should.equal(Ok(run.Finished(run.Completed("noted"))))
  let assert [body] = fake_provider.bodies(fake)
  function_output(body, "call_a")
  |> should.equal("[result elided]")
  function_output(body, "call_c")
  |> should.equal("[condensed] looked up Paris")
  input_items(body)
  |> should.equal([
    #("message", "user"),
    #("function_call", "call_a"),
    #("function_call_output", "call_a"),
    #("function_call", "call_c"),
    #("function_call_output", "call_c"),
    #("message", "user"),
  ])
  fake_provider.stop(fake)
}
