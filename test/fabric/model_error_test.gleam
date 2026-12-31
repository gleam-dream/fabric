//// A failed model call is an opaque `model.ModelError` with a stable kind,
//// whether another attempt may help, and the provider's delay before it.
//// `fabric/llm` maps llm_wire's typed failure and its `Retry-After`, and the
//// runner waits that delay before the retry.

import fabric
import fabric/agent
import fabric/internal/model_port
import fabric/llm
import fabric/model
import fabric/policy
import fabric/run
import fabric/support
import fabric/support/fake_provider
import gleam/bit_array
import gleam/http/request as http_request
import gleam/http/response
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import gleeunit/should
import http_gun
import http_gun/config as http_config
import http_gun/deadline
import http_gun/error as http_error
import http_gun/testing as http_testing
import llm_wire
import llm_wire/message
import llm_wire/openai
import llm_wire/testing
import sinal/correlation

pub fn kinds_decide_whether_a_retry_may_help_test() {
  [
    #(model.Unreachable, True),
    #(model.TimedOut, True),
    #(model.RateLimited, True),
    #(model.Overloaded, True),
    #(model.Rejected, False),
    #(model.InvalidRequest, False),
    #(model.InvalidReply, False),
    #(model.Crashed, False),
    #(model.Other, False),
  ]
  |> list.each(fn(case_) {
    let #(kind, retryable) = case_
    let error = model.error(kind, "detail")
    model.error_kind(error) |> should.equal(kind)
    model.is_retryable(error) |> should.equal(retryable)
    model.retry_after(error) |> should.equal(None)
  })
}

pub fn an_error_carries_its_detail_and_delay_test() {
  let error =
    model.error(model.RateLimited, "slow down")
    |> model.with_retry_after(duration.seconds(2))
  model.error_detail(error) |> should.equal("slow down")
  model.retry_after(error) |> should.equal(Some(duration.seconds(2)))
  model.describe_error(error)
  |> should.equal("rate limited: slow down (retry after 2000 ms)")
}

/// A playback client that answers every request with `replies`, in order.
fn client(replies: List(testing.Reply), delay: Option(duration.Duration)) {
  let assert Ok(prepared) =
    llm_wire.prepare(
      testing.config(),
      llm_wire.request("m", [message.User("hi")]),
    )
  let exchanges =
    list.index_map(replies, fn(reply, index) {
      let exchange = testing.exchange(prepared, reply)
      case index, delay {
        0, Some(delay) -> testing.with_retry_after(exchange, delay)
        _, _ -> exchange
      }
    })
  let assert Ok(client) =
    http_testing.script(exchanges)
    |> http_testing.matching(fn(_, _) { True })
    |> http_testing.playback(http_config.default())
  client
}

fn request() -> model.Request {
  model.Request(
    run: run.new_id(),
    turn: 1,
    correlation: correlation.from_key("model-error"),
    system: None,
    messages: [model.UserMessage("hi")],
    tools: [],
    answer: None,
    cache_breakpoints: [],
    timeout: None,
  )
}

fn failure(client: http_gun.Client) -> model.ModelError {
  let assert Error(error) =
    model_port.call(llm.model(client, testing.config(), "m"), request())
  error
}

/// A 429 with `Retry-After` is a retryable `RateLimited` error that keeps
/// the provider's delay; the Retry-After is no longer dropped.
pub fn a_rate_limit_keeps_the_providers_delay_test() {
  let error =
    failure(client(
      [testing.rate_limited(message.Custom("scripted"))],
      Some(duration.seconds(1)),
    ))
  model.error_kind(error) |> should.equal(model.RateLimited)
  model.is_retryable(error) |> should.be_true
  model.retry_after(error) |> should.equal(Some(duration.seconds(1)))
}

pub fn statuses_map_to_kinds_test() {
  let kind = fn(status) {
    failure(client(
      [testing.http_status(message.Custom("scripted"), status, "no")],
      None,
    ))
    |> model.error_kind
  }
  kind(401) |> should.equal(model.Rejected)
  kind(503) |> should.equal(model.Overloaded)
  kind(408) |> should.equal(model.TimedOut)
}

/// The code of a 429 whose body broke off is unknown. It is tried again after
/// the provider's delay; a part that names a used-up quota is not.
pub fn a_rate_limit_whose_body_breaks_off_is_retryable_test() {
  let cut = fn(arrived) {
    let dropped =
      http_error.new(
        http_error.RequestFailed(http_error.PeerClosed),
        http_error.MaybeSent,
      )
    let exchange =
      http_testing.exchange(
        http_request.new() |> http_request.set_body(<<>>),
        http_testing.Respond(
          response.new(429)
            |> response.set_header("retry-after", "2")
            |> response.set_body([bit_array.from_string(arrived)]),
          http_testing.Aborted(dropped),
        ),
      )
    let assert Ok(client) =
      http_testing.script([exchange])
      |> http_testing.matching(fn(_, _) { True })
      |> http_testing.playback(http_config.default())
    let assert Error(error) =
      model_port.call(
        llm.model(client, openai.new("key") |> openai.config, "m"),
        request(),
      )
    http_gun.stop(client)
    error
  }
  let unknown = cut("{\"error\":{\"mess")
  model.error_kind(unknown) |> should.equal(model.RateLimited)
  model.retry_after(unknown) |> should.equal(Some(duration.seconds(2)))

  cut("{\"error\":{\"message\":\"no\",\"code\":\"insufficient_quota\"}}")
  |> model.error_kind
  |> should.equal(model.Rejected)
}

/// The runner waits the provider's delay, not its own shorter backoff,
/// before the retry; the retry then succeeds.
pub fn a_retry_waits_the_providers_delay_test() {
  let desk =
    agent.new(
      "rate-limited",
      llm.model(
        client(
          [
            testing.rate_limited(message.Custom("scripted")),
            testing.text("done"),
          ],
          Some(duration.seconds(1)),
        ),
        testing.config(),
        "m",
      ),
      [],
      policy.always_allow(),
    )
    |> agent.with_model_retry_delay(duration.milliseconds(1))
    |> support.agent
  let started = now()
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "hi",
      correlation: None,
    )
  fabric.await(handle, within: duration.seconds(10))
  |> should.equal(Ok(run.Finished(run.Completed("done"))))
  { now() - started >= 1000 } |> should.be_true
}

/// How a run of `model` ends when every model call may be tried again at once,
/// at most `max_turns` times.
fn ending(model: model.Model, max_turns: Int) -> run.Outcome(String) {
  let desk =
    agent.new("ending", model, [], policy.always_allow())
    |> agent.with_model_retry_delay(duration.milliseconds(1))
    |> agent.with_max_turns(max_turns)
    |> support.agent
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "hi",
      correlation: None,
    )
  let assert Ok(run.Finished(outcome)) =
    fabric.await(handle, within: duration.seconds(10))
  outcome
}

/// Anthropic reports the input it has read before it writes an answer. When it
/// then fails, those tokens are spent, and they count against the run's budget.
pub fn tokens_of_failed_calls_end_the_run_on_its_budget_test() -> Nil {
  let overloaded =
    testing.events([
      "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude\",\"content\":[],\"usage\":{\"input_tokens\":40000,\"output_tokens\":1}}}\n\n",
      "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n\n",
    ])
  let provider = fake_provider.start(list.repeat(overloaded, 5))
  let desk =
    agent.new(
      "spender",
      llm.model(provider.client, fake_provider.anthropic(provider), "m"),
      [],
      policy.always_allow(),
    )
    |> agent.with_model_retry_delay(duration.milliseconds(1))
    |> agent.with_token_budget(100_000)
    |> support.agent
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "hi",
      correlation: None,
    )
  fabric.await(handle, within: duration.seconds(10))
  |> should.equal(
    Ok(run.Finished(run.BudgetExhausted(run.TokenLimit(100_000, 120_003)))),
  )
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert run.AllKept(calls) = snapshot.model_calls
  let assert [
    run.CallFailed(turn: 1, ..),
    run.CallFailed(turn: 2, ..),
    run.CallFailed(turn: 3, ..),
  ] = calls
  fake_provider.stop(provider)
}

/// A model of the application's own that reports a count no provider can have
/// sent fails its run, and the count reaches neither the totals nor the replies.
pub fn an_impossible_count_of_a_failed_call_fails_the_run_test() -> Nil {
  let broken =
    model.error(model.Overloaded, "busy")
    |> model.with_usage(model.Usage(-1, 0, None, None, None))
  let desk =
    agent.new(
      "broken",
      model.new(fn(_) { Error(broken) }),
      [],
      policy.always_allow(),
    )
    |> support.agent
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "hi",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Failed(run.ModelFailed(error)))) =
    fabric.await(handle, within: duration.seconds(10))
  model.error_kind(error) |> should.equal(model.InvalidReply)
  let assert Ok(snapshot) = fabric.snapshot(handle)
  snapshot.usage |> should.equal(run.TokenUsage(0, 0, 0, None, None, None))
  snapshot.model_calls |> should.equal(run.AllKept([]))
}

/// A stop reason that LLM Wire does not know fails the call after the provider
/// has counted the whole answer.
pub fn an_unrecognized_stop_keeps_its_usage_test() -> Nil {
  let stopped =
    testing.unrecognized_stop("pause_turn", "half")
    |> testing.with_usage(message.Usage(30, 7, 37, None, None, None))
  let error = failure(client([stopped], None))
  model.error_kind(error) |> should.equal(model.InvalidReply)
  model.error_usage(error)
  |> should.equal(Some(model.Usage(30, 7, None, None, None)))
}

/// Once a deadline that the application set on its HTTP client has passed, no
/// later call through that client can succeed: the run ends at the first.
pub fn a_passed_deadline_of_the_client_ends_the_run_test() {
  let provider = fake_provider.start([testing.text("never asked for")])
  let late =
    http_gun.with_deadline(
      provider.client,
      deadline.after(duration.milliseconds(0)),
    )
  let assert run.Failed(run.ModelFailed(error)) =
    ending(llm.model(late, fake_provider.scripted(provider), "m"), 3)
  model.error_kind(error) |> should.equal(model.Other)
  string.contains(model.error_detail(error), "deadline exceeded")
  |> should.be_true
  fake_provider.bodies(provider) |> should.equal([])
  fake_provider.stop(provider)
}

/// OpenAI's reference puts the code of a streaming `error` event at its top
/// level. A rate limit reported that way is tried again.
pub fn a_rate_limit_in_openais_flat_error_event_is_tried_again_test() {
  let limited =
    testing.events([
      "event: error\ndata: {\"type\":\"error\",\"code\":\"rate_limit_exceeded\",\"message\":\"Rate limit reached.\",\"param\":null,\"sequence_number\":1}\n\n",
    ])
  let provider =
    fake_provider.start([
      limited,
      testing.events_for(message.OpenAI, testing.text("done")),
    ])
  ending(llm.model(provider.client, fake_provider.openai(provider), "m"), 3)
  |> should.equal(run.Completed("done"))
  fake_provider.bodies(provider) |> list.length |> should.equal(2)
  fake_provider.stop(provider)
}

/// A model function's own error keeps its kind in the stored outcome.
pub fn a_stored_failure_keeps_its_kind_test() {
  let desk =
    agent.new(
      "rejected",
      model.new(fn(_) {
        Error(
          model.error(model.Rejected, "bad key")
          |> model.with_retry_after(duration.seconds(3)),
        )
      }),
      [],
      policy.always_allow(),
    )
    |> support.agent
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "hi",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Failed(run.ModelFailed(error)))) =
    fabric.await(handle, within: duration.seconds(5))
  error
  |> should.equal(
    model.error(model.Rejected, "bad key")
    |> model.with_retry_after(duration.seconds(3)),
  )
}

@external(erlang, "fabric_ffi", "now_ms")
fn now() -> Int

/// A provider that reports its input and then stays silent past the agent's
/// model timeout has spent those tokens. The model learns the timeout, so it
/// ends the call itself and reports them.
pub fn tokens_of_timed_out_calls_end_the_run_on_its_budget_test() -> Nil {
  let provider = fake_provider.start_silent(list.repeat(started(40_000), 5))
  let desk =
    agent.new(
      "silent-provider",
      llm.model(provider.client, fake_provider.anthropic(provider), "m"),
      [],
      policy.always_allow(),
    )
    |> agent.with_model_timeout(run.After(duration.milliseconds(300)))
    |> agent.with_model_retry_delay(duration.milliseconds(1))
    |> agent.with_token_budget(100_000)
    |> support.agent
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "hi",
      correlation: None,
    )
  fabric.await(handle, within: duration.seconds(20))
  |> should.equal(
    Ok(run.Finished(run.BudgetExhausted(run.TokenLimit(100_000, 120_003)))),
  )
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert run.AllKept([
    run.CallFailed(turn: 1, ..),
    run.CallFailed(turn: 2, ..),
    run.CallFailed(turn: 3, ..),
  ]) = snapshot.model_calls
  fake_provider.stop(provider)
}

/// The request's time limit shortens LLM Wire's own bound and never lengthens
/// it: the smaller of the two ends the call, and its error keeps the usage.
pub fn the_smaller_of_two_time_limits_ends_the_call_test() -> Nil {
  let ends_early = fn(wire_limit, request_limit) {
    let provider = fake_provider.start_silent([started(10)])
    let config =
      fake_provider.anthropic(provider)
      |> llm_wire.with_call_timeout(duration.milliseconds(wire_limit))
    let began = timestamp.system_time()
    let assert Error(error) =
      model_port.call(
        llm.model(provider.client, config, "m"),
        model.Request(
          ..request(),
          timeout: option.map(request_limit, duration.milliseconds),
        ),
      )
    let took = timestamp.difference(began, timestamp.system_time())
    fake_provider.stop(provider)
    assert model.error_kind(error) == model.TimedOut
    assert model.error_usage(error)
      == Some(model.Usage(10, 1, None, None, None))
    duration.to_milliseconds(took) < 10_000
  }
  assert ends_early(20_000, Some(250))
  assert ends_early(250, Some(20_000))
  assert ends_early(250, None)
}

/// The start of an Anthropic answer, which reports the input it has read.
fn started(input_tokens: Int) -> testing.Reply {
  testing.events([
    "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude\",\"content\":[],\"usage\":{\"input_tokens\":"
    <> int.to_string(input_tokens)
    <> ",\"output_tokens\":1}}}\n\n",
  ])
}
