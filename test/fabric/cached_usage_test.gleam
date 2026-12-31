//// A provider's cache counts reach the run: each reply keeps the parts of
//// its input read from and written to the provider's prompt cache, the
//// run's totals sum them, and the record stores them from version 11. The
//// input total, which the token budget counts, includes the cached input.

import fabric
import fabric/agent
import fabric/input
import fabric/internal/controller
import fabric/internal/record
import fabric/internal/registry
import fabric/llm
import fabric/model
import fabric/policy
import fabric/run
import fabric/support
import fabric/support/fake_provider
import gleam/option.{None, Some}
import gleam/time/duration
import gleeunit/should
import llm_wire/message
import llm_wire/testing
import sinal/correlation

fn answered(usage: message.Usage) -> fabric.Run(Nil, String) {
  let fake =
    fake_provider.start([
      testing.text("Sunny.")
      |> testing.with_usage(usage)
      |> testing.events_for(message.Anthropic, _),
    ])
  let agent =
    agent.new(
      "agent",
      llm.model(fake.client, fake_provider.anthropic(fake), "a-model"),
      [],
      policy.always_allow(),
    )
    |> support.agent
  let assert Ok(started) =
    fabric.start(
      support.store(),
      agent,
      id: run.new_id(),
      context: Nil,
      prompt: "weather",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed("Sunny."))) =
    fabric.await(started, within: duration.seconds(10))
  fake_provider.stop(fake)
  started
}

pub fn a_replys_cache_counts_reach_the_reply_and_the_totals_test() {
  let run = answered(message.Usage(100, 7, 107, None, Some(60), Some(30)))
  let assert Ok(snapshot) = fabric.snapshot(run)
  snapshot.usage
  |> should.equal(run.TokenUsage(100, 7, 0, None, Some(60), Some(30)))
  let assert run.AllKept([reply]) = snapshot.model_calls
  let assert Some(usage) = run.call_usage(reply)
  #(usage.input_tokens, usage.cache_read_tokens, usage.cache_write_tokens)
  |> should.equal(#(100, Some(60), Some(30)))
}

pub fn a_reply_without_cache_counts_reports_none_test() {
  let run = answered(message.Usage(100, 7, 107, None, None, None))
  let assert Ok(snapshot) = fabric.snapshot(run)
  snapshot.usage
  |> should.equal(run.TokenUsage(100, 7, 0, None, None, None))
}

/// A state that answered one attempt with `usage`.
fn answered_state(usage: model.Usage) -> controller.State {
  let assert Ok(tools) = registry.new([])
  let env =
    controller.Env(
      registry: tools,
      policy: policy.always_allow(),
      context: Nil,
      system: None,
      approval_expiry: None,
      clock: fn() { 0 },
      answer: None,
      check_answer: fn(_) { Ok(Nil) },
      answer_attempts: 1,
      child_ids: controller.DerivedChildIds,
      handovers: True,
      view: None,
      status_lines: True,
      prompt_cache: None,
    )
  let assert Ok(prompt) = input.new([], "go")
  let #(state, _) =
    controller.start_with_input(
      env,
      "cached",
      run.DefinitionId("agent", 1),
      controller.Limits(3, None, 0, 0),
      prompt,
      None,
      0,
      correlation.from_key("cached"),
      "cached",
    )
  controller.State(
    ..state,
    turns_used: 1,
    usage: controller.add_usage(run.no_tokens(), Some(usage)),
    model_calls: run.AllKept([
      run.CallReplied(1, Some(usage), duration.milliseconds(5)),
    ]),
  )
}

pub fn the_record_stores_cache_counts_from_version_11_test() {
  let state =
    answered_state(model.Usage(
      input_tokens: 100,
      output_tokens: 7,
      thought_tokens: None,
      cache_read_tokens: Some(60),
      cache_write_tokens: Some(30),
    ))
  record.decode(record.encode(state)) |> should.equal(Ok(state))
}

/// An earlier writer has no place for the cache counts: the run it stores
/// reads back without them, its other totals whole.
pub fn an_older_writer_leaves_the_cache_counts_out_test() {
  let without =
    answered_state(model.Usage(
      input_tokens: 100,
      output_tokens: 7,
      thought_tokens: None,
      cache_read_tokens: None,
      cache_write_tokens: None,
    ))
  let state =
    answered_state(model.Usage(
      input_tokens: 100,
      output_tokens: 7,
      thought_tokens: None,
      cache_read_tokens: Some(60),
      cache_write_tokens: Some(30),
    ))
  let assert Ok(ten) = record.writer(10)
  let assert Ok(encoded) = record.encode_as(state, ten)
  let assert Ok(decoded) = record.decode(encoded)
  #(decoded.usage, decoded.model_calls)
  |> should.equal(#(without.usage, without.model_calls))
}

pub fn an_older_writer_stores_usage_without_cache_counts_whole_test() {
  let state =
    answered_state(model.Usage(
      input_tokens: 100,
      output_tokens: 7,
      thought_tokens: None,
      cache_read_tokens: None,
      cache_write_tokens: None,
    ))
  let assert Ok(ten) = record.writer(10)
  let assert Ok(encoded) = record.encode_as(state, ten)
  record.decode(encoded) |> should.equal(Ok(state))
}
