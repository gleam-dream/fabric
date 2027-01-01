import fabric/model
import fabric/run
import gleam/option.{None, Some}
import sinal/correlation

fn request(system) {
  model.Request(
    run: run.new_id(),
    turn: 1,
    correlation: correlation.from_key("call-test"),
    system:,
    messages: [],
    tools: [],
    answer: None,
    cache_breakpoints: [],
    timeout: None,
  )
}

pub fn call_runs_the_model_function_test() {
  let echo_system =
    model.new(fn(request: model.Request) {
      let assert Some(system) = request.system
      Ok(model.FinalAnswer(system, None))
    })
  assert model.call(echo_system, request(Some("hi")))
    == Ok(model.FinalAnswer("hi", None))
}

pub fn call_returns_the_model_error_test() {
  let failing = model.new(fn(_) { Error(model.error(model.Rejected, "no")) })
  let assert Error(error) = model.call(failing, request(None))
  assert model.error_kind(error) == model.Rejected
}
