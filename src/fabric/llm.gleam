//// Adapts an llm_wire provider to the Fabric model port.
////
//// Fabric owns the conversation. Every request is prepared from its stored
//// transcript; each tool response retains provider-owned data alongside its
//// original text and calls. The same path preserves signed Google parts and
//// custom adapter data across pauses and restarts, without a live continuation.
//// The turn's provider metadata is stored with llm_wire's replay codec
//// under the `llm_wire.turn.v1` tag; earlier records still decode.
//// llm_wire validates provider data and exact result coverage before I/O.
////
//// A request's cache breakpoints (`agent.with_prompt_cache`) go to llm_wire,
//// which marks them with `cache_control` on Anthropic and leaves them out
//// on OpenAI and Google.
////
//// A call's arguments are replayed exactly as the model sent them, even
//// when they were not a JSON object and were answered with
//// `invalid_arguments`; llm_wire encodes such text for each provider
//// (Anthropic and Google wrap it as `{"unparsed_arguments": text}`, OpenAI
//// sends it verbatim).
////
//// The adapter asks llm_wire to report invalid tool calls rather than fail
//// the turn (`tool.ReportInvalidToolCalls`): every call reaches Fabric, whose
//// registry answers an unknown tool or malformed arguments per call, as for
//// any other model. Names outside the tool-name grammar, duplicate call ids,
//// and bounds still fail the turn in llm_wire.
////
//// An agent with a typed answer (`agent.with_answer`) puts its schema on
//// every `model.Request` (`request.answer`); the adapter asks the provider
//// for it with `llm_wire.with_output`, named `answer`, as OpenAI's and
//// Anthropic's JSON Schema output format or Google's response schema.
//// llm_wire validates the reply against the schema; a final text that does
//// not match is still returned as the `FinalAnswer`, so that Fabric asks
//// the model to correct it (`agent.with_answer_attempts`) or ends the run
//// with `run.AnswerInvalid`, keeping the text.
////
//// Providers need an object at the root of an output schema. An answer
//// whose schema has another root (a string, a number, a boolean, a list, a
//// nullable value or a `codec.union`) is wrapped for the provider as
//// `{"answer": <schema>}` and unwrapped before Fabric reads it, so the
//// agent's codec stays the natural type and the run stores the answer's
//// own JSON, never the wrapper: `[1, 2]`, not `{"answer": [1, 2]}`. A reply
//// that is not the wrapper is kept as sent, for the corrective turn. A
//// schema the provider still cannot take (llm_wire's strict output refuses
//// a `codec.union` at any depth, and Google a nullable value) fails the
//// turn as `model.InvalidRequest`.
////
//// A model that declines in its own words (`llm_wire.Refused`) and a
//// provider's content filter (`error.ContentFiltered`, the prompt blocked or
//// the output stopped) are both a `model.Refusal`, so the run ends as
//// `run.Refused`. A filter's reason is `error.describe`'s line, which keeps
//// the stage and the provider's own reason, such as
//// `"Provider content filter stopped the output: SAFETY"`.
////
//// Any other failed call becomes a `model.ModelError` whose kind follows
//// `llm_wire.advise`: a failure llm_wire says another attempt may help is
//// `RateLimited` (HTTP 429 or a rate-limit code), `TimedOut` (a timer or
//// HTTP 408), `Unreachable` (the connection) or `Overloaded`, and is
//// retried; a provider's `Retry-After` becomes the error's `retry_after`,
//// which Fabric waits before the retry. A 429 whose body broke off is
//// `RateLimited` too. Any other failure is `Rejected` (a
//// status the provider will answer again), `InvalidRequest` (nothing was
//// sent), `InvalidReply` or `Other`, and stops the run.
////
//// A deadline that the application set on `client` with
//// `http_gun.with_deadline` stops the run once it has passed, as `Other`: no
//// later call through that client can succeed. An error status that arrived
//// before the deadline cut its body keeps its own kind. If that kind is
//// retried, the next call is refused before it is sent and stops the run.

import fabric/media.{type Media}
import fabric/model.{type Model, type ModelError, type Reply, type Request}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import gleam/time/duration
import http_gun
import http_gun/error as http_error
import json/blueprint/codec
import json/blueprint/contract
import json/blueprint/value
import llm_wire
import llm_wire/cache
import llm_wire/error
import llm_wire/generation
import llm_wire/message
import llm_wire/tool

/// A model backed by llm_wire. `client` is the caller's started HTTP Gun
/// client: its destination, trust and connection policy apply to every
/// turn, and Fabric neither starts nor stops it. Each turn runs through
/// `http_gun.with_correlation(client, request.correlation)`, so the HTTP and
/// llm_wire events of a turn carry its run's correlation (see
/// `fabric.start`) and one model, and one agent, serves every run. `config`
/// owns the provider, endpoint, credentials, limits, and timeouts. Nothing
/// is allocated until a turn runs. Killing the task that runs a turn closes
/// its HTTP stream.
///
/// A turn ends at the first of these bounds: the agent's model timeout
/// (`agent.with_model_timeout`, which reaches the model as
/// `Request.timeout`), llm_wire's whole call
/// (`llm_wire.with_call_timeout`, 600 s by default), its wait for the first
/// token (`llm_wire.with_first_token_timeout`, 180 s by default) and its gap
/// between provider events (`llm_wire.with_idle_timeout`, 60 s by default).
/// At each of them the turn's error holds the tokens the provider had
/// reported by then (`model.error_usage`). Anthropic reports the input when it
/// starts to answer. A provider that reports only at the end of an answer has
/// reported none for a turn that is cut.
/// The whole call replaces the HTTP Gun client's request timeout. Set the
/// model timeout and the whole call to the longest generation the agent
/// accepts; an unbounded model timeout still ends at the whole call.
pub fn model(
  client: http_gun.Client,
  config: llm_wire.Config,
  model_id: String,
) -> Model {
  configured_model(client, config, model_id, generation.default())
}

/// A model with fixed generation controls. Every turn applies these settings,
/// including after application reconstruction. Fabric retains ownership of
/// messages, tools, output decoding and correlation. Invalid settings fail
/// during preparation before HTTP execution. The application supplies settings
/// again on reconstruction; they are not persisted in execution records.
pub fn configured_model(
  client: http_gun.Client,
  config: llm_wire.Config,
  model_id: String,
  settings: generation.Settings,
) -> Model {
  let config =
    llm_wire.with_tool_call_checks(config, tool.ReportInvalidToolCalls)
  model.new(fn(request) { call(client, config, model_id, settings, request) })
}

fn call(
  client: http_gun.Client,
  config: llm_wire.Config,
  model_id: String,
  settings: generation.Settings,
  request: Request,
) -> Result(Reply, ModelError) {
  use tools <- result.try(list.try_map(request.tools, declaration))
  use messages <- result.try(wire_messages(request))
  let config = within(config, request.timeout)
  let wire_request =
    llm_wire.request(model_id, messages)
    |> llm_wire.with_generation(settings)
    |> llm_wire.with_tools(tools)
    |> llm_wire.with_cache_breakpoints(cache_breakpoints(request))
  let client = http_gun.with_correlation(client, request.correlation)
  case request.answer {
    None -> execute(client, config, wire_request, Ok)
    Some(schema) -> {
      let answer = contract.value_codec(contract.from_schema(schema))
      case object_root(schema) {
        True ->
          llm_wire.with_output(wire_request, answer_name, answer)
          |> execute(client, config, _, Ok)
        False ->
          llm_wire.with_output(wire_request, answer_name, {
            use <- codec.record
            use value <- codec.field(wrapper_field, answer, get: fn(value) {
              value
            })
            codec.build(value)
          })
          |> execute(client, config, _, unwrap)
      }
    }
  }
}

/// `config` with its whole call bounded by `timeout` too. A configuration that
/// allows less keeps its own bound.
fn within(
  config: llm_wire.Config,
  timeout: Option(duration.Duration),
) -> llm_wire.Config {
  case timeout {
    None -> config
    Some(timeout) ->
      case duration.compare(timeout, llm_wire.call_timeout(config)) {
        order.Lt -> llm_wire.with_call_timeout(config, timeout)
        order.Eq | order.Gt -> config
      }
  }
}

/// The name of the answer's output format, which providers require.
const answer_name = "answer"

/// The property that holds an answer whose schema has no object root.
const wrapper_field = "answer"

fn object_root(schema: codec.Schema) -> Bool {
  case codec.view(schema) {
    codec.ObjectSchema(_) -> True
    _ -> False
  }
}

/// The answer's own JSON inside a wrapped reply, or `Error(Nil)` for a
/// reply that is not the wrapper.
fn unwrap(text: String) -> Result(String, Nil) {
  case value.parse(text, value.default_limits()) {
    Ok(value.Object([#(field, inner)])) if field == wrapper_field ->
      Ok(value.to_string(inner))
    _ -> Error(Nil)
  }
}

/// Runs one turn. The answer's text is the `FinalAnswer`, whatever its
/// decoded `output`: Fabric reads it with the agent's own codec. `answer`
/// takes a wrapped answer's own JSON out of the reply's text; a text it
/// refuses is kept as sent.
fn execute(
  client: http_gun.Client,
  config: llm_wire.Config,
  wire_request: llm_wire.Request(output),
  answer: fn(String) -> Result(String, Nil),
) -> Result(Reply, ModelError) {
  let answer = fn(text) { answer(text) |> result.unwrap(text) }
  use prepared <- result.try(
    llm_wire.prepare(config, wire_request)
    |> result.map_error(fn(error) {
      model.error(model.InvalidRequest, error.describe_prepare_error(error))
    }),
  )
  case llm_wire.run(client, prepared) {
    Ok(llm_wire.Answer(text:, usage:, ..)) ->
      Ok(model.FinalAnswer(answer(text), usage_of(usage)))
    Ok(llm_wire.NeedsTools(turn:, usage:, ..)) ->
      Ok(model.ToolRequest(from_wire_turn(turn), usage_of(usage)))
    Ok(llm_wire.OutputLimited(partial_text:, usage:, ..)) ->
      Ok(model.Truncated(partial_text, usage_of(usage)))
    Ok(llm_wire.Refused(reason:, usage:)) ->
      Ok(model.Refusal(reason, usage_of(usage)))
    // A stop reason llm_wire does not recognize says nothing about whether
    // the text is complete, and its calls were never admitted. Fabric takes
    // neither: the reply is unusable and not retried, since the same request
    // would likely stop the same way.
    Ok(llm_wire.UnrecognizedStop(usage:, reason:, partial_text:, partial_calls:)) ->
      model.error(
        model.InvalidReply,
        unrecognized_stop(reason, partial_text, partial_calls),
      )
      |> spent(usage)
      |> Error
    // A provider's safety stop is a refusal too: the run ends as
    // `run.Refused` with the provider's stage and reason.
    Error(llm_wire.Failure(
      error: error.ContentFiltered(..) as filtered,
      usage:,
      ..,
    )) -> Ok(model.Refusal(error.describe(filtered), usage_of(usage)))
    // A final answer outside the schema is the model's answer all the
    // same: Fabric asks for a correction or ends the run with
    // `AnswerInvalid`, keeping the text.
    Error(llm_wire.Failure(
      error: error.InvalidOutput(raw_output:, ..),
      usage:,
      ..,
    )) -> Ok(model.FinalAnswer(answer(raw_output), usage_of(usage)))
    Error(failure) -> Error(failure_of(failure))
  }
}

fn unrecognized_stop(
  reason: String,
  partial_text: String,
  partial_calls: List(message.ToolCall),
) -> String {
  "the provider stopped for a reason Fabric does not recognize ("
  <> reason
  <> "); "
  <> int.to_string(string.byte_size(partial_text))
  <> " bytes of text and "
  <> int.to_string(list.length(partial_calls))
  <> " tool calls were not used"
}

fn declaration(spec: model.ToolSpec) -> Result(tool.Tool, ModelError) {
  let contract = contract.from_schema(spec.schema)
  // A tool name outside the providers' grammar cannot be sent; retrying does
  // not help.
  tool.from_contract(spec.name, spec.description, contract)
  |> result.map_error(fn(error) {
    model.error(model.InvalidRequest, tool.describe_error(error))
  })
}

fn wire_messages(
  request: Request,
) -> Result(List(message.Message), ModelError) {
  let system = case request.system {
    Some(text) -> [message.System(text)]
    None -> []
  }
  use rest <- result.map(list.try_map(request.messages, wire_message))
  list.append(system, rest)
}

/// The request's cache breakpoints in llm_wire's count, which places the
/// system prompt first as a message of its own: a position after it moves
/// by one, and `after: 0` still ends after the tools and the system prompt.
fn cache_breakpoints(request: Request) -> List(cache.CacheBreakpoint) {
  let shift = case request.system {
    Some(_) -> 1
    None -> 0
  }
  list.map(request.cache_breakpoints, fn(mark) {
    let after = case mark.after {
      0 -> 0
      after -> after + shift
    }
    let ttl = case mark.ttl {
      model.FiveMinutes -> cache.FiveMinutes
      model.OneHour -> cache.OneHour
    }
    cache.CacheBreakpoint(after:, ttl:)
  })
}

/// Call ids and tool names in history are checked by `llm_wire.prepare`.
fn wire_message(message: model.Message) -> Result(message.Message, ModelError) {
  case message {
    model.UserMessage(text) -> Ok(message.User(text))
    model.AssistantMessage(turn) ->
      restore_turn(turn) |> result.map(message.Assistant)
    model.ToolResultMessage(call_id, content, []) ->
      Ok(message.ToolResult(call_id, content))
    // Media reach the model inside the call's result, after its text
    // (ADR 0048).
    model.ToolResultMessage(call_id, content, items) ->
      Ok(
        message.ToolResultParts(call_id, [
          message.TextPart(content),
          ..list.map(items, media_part)
        ]),
      )
    // Carried-over view history reaches a model without a view as plain
    // messages; a model with a view receives its stubs from the view.
    model.ElidedResultMessage(call_id, _) ->
      Ok(message.ToolResult(call_id, "[result elided]"))
    model.CondensedMessage(call_id, summary, _) ->
      Ok(message.ToolResult(call_id, "[condensed] " <> summary))
    // A status line is a user message of its own (ADR 0044).
    model.StatusLine(text) -> Ok(message.User(text))
  }
}

fn to_wire_call(call: model.ToolCall) -> message.ToolCall {
  message.ToolCall(
    id: call.id,
    name: call.name,
    arguments_json: call.arguments_json,
    provider_id: call.provider_id,
    provider_state: call.provider_state,
  )
}

fn from_wire_call(call: message.ToolCall) -> model.ToolCall {
  model.tool_call(
    id: call.id,
    name: call.name,
    arguments_json: call.arguments_json,
  )
  |> model.with_provider_replay(
    id: call.provider_id,
    state: call.provider_state,
  )
}

fn usage_of(usage: Option(message.Usage)) -> Option(model.Usage) {
  option.map(usage, fn(usage) {
    model.Usage(
      input_tokens: usage.input_tokens,
      output_tokens: usage.output_tokens,
      thought_tokens: usage.thought_tokens,
      cache_read_tokens: usage.cache_read_tokens,
      cache_write_tokens: usage.cache_write_tokens,
    )
  })
}

/// `error` with the tokens the provider reported before the call failed.
fn spent(error: ModelError, usage: Option(message.Usage)) -> ModelError {
  case usage_of(usage) {
    Some(usage) -> model.with_usage(error, usage)
    None -> error
  }
}

/// The wire library classifies the cause and Fabric chooses its retry
/// policy: only a failure that `llm_wire.advise` says another attempt may
/// help becomes a retryable kind, and its provider delay the error's
/// `retry_after`. Unknown prospects stop, except a 429 whose body broke off.
/// Every accepted retry still spends a model turn.
fn failure_of(failure: llm_wire.Failure) -> ModelError {
  let advice = llm_wire.advise(failure)
  let kind = case advice.prospect, failure.error {
    llm_wire.MayHelp, error.Status(429, ..) -> model.RateLimited
    llm_wire.MayHelp, error.Status(408, ..) -> model.TimedOut
    llm_wire.MayHelp, error.Provider(Some(code), _) ->
      case string.contains(code, "rate") || code == "slow_down" {
        True -> model.RateLimited
        False -> model.Overloaded
      }
    llm_wire.MayHelp, error.TimedOut(_) -> model.TimedOut
    llm_wire.MayHelp, error.Http(http) ->
      case http_error.kind(http) {
        http_error.TimedOut -> model.TimedOut
        _ -> model.Unreachable
      }
    llm_wire.MayHelp, _ -> model.Overloaded
    // The part that did not arrive may have named a used-up quota or a passing
    // rate. Fabric retries, because the run's attempts are bounded.
    llm_wire.Unknown, error.Status(429, body: error.CutBody(_), ..) ->
      model.RateLimited
    _, error.Status(..) -> model.Rejected
    _, error.Http(http) ->
      case http_error.kind(http) {
        http_error.InvalidInput | http_error.Refused -> model.InvalidRequest
        http_error.TooLarge -> model.InvalidReply
        _ -> model.Other
      }
    _, error.Protocol(_)
    | _, error.InvalidOutput(..)
    | _, error.LimitExceeded(..)
    -> model.InvalidReply
    _, _ -> model.Other
  }
  let error =
    model.error(kind, llm_wire.describe_failure(failure))
    |> spent(failure.usage)
  case advice.delay {
    llm_wire.ProviderDelay(delay) -> model.with_retry_after(error, delay)
    llm_wire.Backoff -> error
  }
}

// The tag of the stored provider data: llm_wire's replay fields (`provider`,
// `response_id`, `provider_data`). Records written before llm_wire owned the
// codec also carry an `issues` list, which the decoder ignores. A future
// representation change needs a new tag.
const turn_format = "llm_wire.turn.v1"

fn from_wire_turn(turn: message.AssistantTurn) -> model.AssistantTurn {
  let data = json.to_string(message.turn_replay_to_json(turn))
  model.AssistantTurn(
    turn.text,
    list.map(turn.calls, from_wire_call),
    Some(model.ProviderData(turn_format, data)),
  )
}

/// A turn without provider data is an application model's plain turn.
fn restore_turn(
  turn: model.AssistantTurn,
) -> Result(message.AssistantTurn, ModelError) {
  let calls = list.map(turn.calls, to_wire_call)
  case turn.data {
    None ->
      Ok(message.AssistantTurn(
        provider: None,
        text: turn.text,
        calls:,
        response_id: None,
        provider_data: None,
      ))
    Some(model.ProviderData(format, data)) if format == turn_format ->
      json.parse(data, message.turn_replay_decoder(turn.text, calls))
      |> result.replace_error(model.error(
        model.InvalidRequest,
        "Corrupt assistant provider data",
      ))
    Some(_) ->
      Error(model.error(
        model.InvalidRequest,
        "Unsupported assistant provider data format",
      ))
  }
}

/// An image as an inline image; a document as an inline file with its name.
fn media_part(item: Media) -> message.Content {
  case media.file_name(item) {
    Some(file_name) ->
      message.InlineFilePart(
        media.mime_type(item),
        file_name,
        media.base64(item),
      )
    None -> message.InlineImagePart(media.mime_type(item), media.base64(item))
  }
}
