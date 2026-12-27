//// One structured LLM decision as a policy-gated graph activity.
//// llm_wire owns the request; Fabric retains the receipt and its route.
//// Tool rounds belong to a managed agent, not this single-request binding.

import fabric/graph/operation
import fabric/run
import fabric/tool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import http_gun
import json/blueprint/codec
import json/blueprint/value
import llm_wire
import llm_wire/error
import llm_wire/message

pub type Outcome(output) {
  /// Both the validated application value and the provider's original JSON.
  Answer(value: output, raw_json: String)
  /// The model declined (`llm_wire.Refused`), or the provider's content
  /// filter blocked the prompt or stopped the output
  /// (`error.ContentFiltered`); a filter's reason is `error.describe`'s line,
  /// such as `"Provider content filter blocked the prompt: SAFETY"`.
  Refusal(reason: String)
  OutputLimited(partial_text: String)
}

pub type Receipt(output) {
  /// `model` is the requested model, not a resolved provider revision.
  /// Missing usage is not zero usage.
  Receipt(model: String, outcome: Outcome(output), usage: Option(message.Usage))
}

/// What one decision sends: the application's started HTTP Gun client,
/// the llm_wire configuration and a plain request. Build one with `call`.
pub opaque type Call {
  Call(
    client: http_gun.Client,
    config: llm_wire.Config,
    request: llm_wire.Request(String),
  )
}

/// A decision's call: `request` sent through `client` with `config`.
/// Fabric adds the structured output and the run's correlation
/// (`http_gun.with_correlation`); it neither starts nor stops the client.
pub fn call(
  client client: http_gun.Client,
  config config: llm_wire.Config,
  request request: llm_wire.Request(String),
) -> Call {
  Call(client:, config:, request:)
}

/// One structured decision as the graph activity `identity`: `call` builds
/// the request for each admitted input, and the provider's answer, decoded
/// with `output`, becomes the receipt. `name` names the structured output
/// for the provider. Version `identity` when the provider, prompt or output
/// meaning changes. `call` runs only after policy admission. Credentials and
/// the client belong in fresh context, never in the persisted input or
/// receipt.
///
/// Requests must have no tools. Preparation and proven unsent failures are
/// definite (`tool.Explain`); potentially sent failures require
/// reconciliation (`tool.Uncertain`). A provider's content filter is a
/// `Refusal` receipt, not a failure. No implicit retry is made, even when
/// llm_wire reports a transient error.
pub fn decision(
  identity: run.DefinitionId,
  input input: codec.Codec(input),
  output output: codec.Codec(output),
  name name: String,
  call call: fn(context, input) -> Call,
) -> operation.Operation(context, input, Receipt(output)) {
  operation.new(
    identity,
    input,
    receipt_codec(output),
    fn(context, invocation: operation.Invocation, input) {
      let Call(client, config, request) = call(context, input)
      let client = http_gun.with_correlation(client, invocation.correlation)
      perform(client, config, request, name, output)
    },
    fn(failure) { failure },
  )
}

fn perform(
  client: http_gun.Client,
  config: llm_wire.Config,
  request: llm_wire.Request(String),
  output_name: String,
  output: codec.Codec(output),
) -> Result(Receipt(output), tool.Failure) {
  use Nil <- result.try(case llm_wire.tools(request) {
    [] -> Ok(Nil)
    [_, ..] ->
      Error(tool.Explain(
        "structured decision requests cannot declare tools; use a managed agent",
      ))
  })
  use prepared <- result.try(
    llm_wire.prepare(config, llm_wire.with_output(request, output_name, output))
    |> result.map_error(fn(error) {
      tool.Explain(error.describe_prepare_error(error))
    }),
  )
  // llm_wire sends the trimmed name; the receipt records what was sent.
  let model = string.trim(llm_wire.model(request))
  case llm_wire.run(client, prepared) {
    Ok(llm_wire.Answer(output:, text:, usage:)) ->
      Ok(Receipt(model, Answer(output, text), usage))
    Ok(llm_wire.Refused(reason:, usage:)) ->
      Ok(Receipt(model, Refusal(reason), usage))
    // A provider's safety stop is the provider's refusal, kept with its
    // stage and reason, not an uncertain effect.
    Error(llm_wire.Failure(
      error: error.ContentFiltered(..) as filtered,
      usage:,
      ..,
    )) -> Ok(Receipt(model, Refusal(error.describe(filtered)), usage))
    Ok(llm_wire.OutputLimited(partial_text:, partial_calls: [], usage:)) ->
      Ok(Receipt(model, OutputLimited(partial_text), usage))
    // A stop reason llm_wire does not recognize says nothing about whether
    // the partial text is a complete answer. The call has ended, so the
    // decision failed definitely: nothing is uncertain and no receipt is
    // written.
    Ok(llm_wire.UnrecognizedStop(reason:, ..)) ->
      Error(tool.Explain(
        "the provider stopped for a reason Fabric does not recognize ("
        <> reason
        <> "); the decision has no answer",
      ))
    Ok(llm_wire.OutputLimited(partial_calls: [_, ..], ..) as response)
    | Ok(llm_wire.NeedsTools(..) as response) ->
      Error(tool.Uncertain(
        "structured decision returned unexpected tools: "
        <> describe_response(response),
      ))
    Error(other) -> Error(failure(other))
  }
}

fn failure(failure: llm_wire.Failure) -> tool.Failure {
  let detail = llm_wire.describe_failure(failure)
  case failure.sent {
    llm_wire.NotSent -> tool.Explain(detail)
    llm_wire.MaybeSent | llm_wire.Completed -> tool.Uncertain(detail)
  }
}

/// What an unexpected reply asked for, without its arguments.
fn describe_response(response: llm_wire.Outcome(output)) -> String {
  case response {
    llm_wire.NeedsTools(turn:, ..) ->
      int.to_string(list.length(turn.calls)) <> " tool calls"
    llm_wire.OutputLimited(partial_calls:, ..) ->
      "an output-limited reply with "
      <> int.to_string(list.length(partial_calls))
      <> " partial tool calls"
    llm_wire.Answer(..) -> "an answer"
    llm_wire.Refused(..) -> "a refusal"
    llm_wire.UnrecognizedStop(reason:, ..) -> "a stop for reason " <> reason
  }
}

/// A versioned durable receipt, independent of the provider's output schema.
/// Native answers must agree with the original JSON. Restoration decodes that
/// JSON with the deployed output codec; it never contacts the provider.
///
/// A receipt is written as the `fabric.graph.llm.v2` object
/// `{"format", "model", "outcome", "usage"}`. A `fabric.graph.llm.v1`
/// receipt, the nested array an earlier release wrote, still decodes.
pub fn receipt_codec(
  output: codec.Codec(output),
) -> codec.Codec(Receipt(output)) {
  // Compose the envelope inside the callback. Capturing the nested combinators
  // here amplifies their closure environments when OTP copies a graph's work
  // into its owned tasks. Only the application's output codec crosses that seam.
  codec.custom(
    encode: fn(receipt) { codec.encode(receipt_fields(output), receipt) },
    decode: fn(saved) {
      case saved {
        value.Array(_) -> codec.decode(legacy_receipt_fields(output), saved)
        _ -> codec.decode(receipt_fields(output), saved)
      }
    },
    schema: None,
  )
}

fn receipt_fields(output: codec.Codec(output)) -> codec.Codec(Receipt(output)) {
  let fields = {
    use <- codec.record
    use _ <- codec.field(
      "format",
      codec.string_enum([#("fabric.graph.llm.v2", Nil)]),
      get: fn(_) { Nil },
    )
    use model <- codec.field("model", codec.string(), get: fn(r) { r.model })
    use outcome <- codec.field("outcome", outcome_codec(output), get: fn(r) {
      r.outcome
    })
    use usage <- codec.field("usage", codec.nullable(usage_codec()), get: fn(r) {
      r.usage
    })
    codec.build(fn(row) {
      Receipt(model: model(row), outcome: outcome(row), usage: usage(row))
    })
  }
  codec.try_map(fields, decode: checked_receipt, encode: Ok)
}

fn checked_receipt(
  receipt: Receipt(output),
) -> Result(Receipt(output), String) {
  check_receipt(receipt) |> result.replace(receipt)
}

fn outcome_codec(output: codec.Codec(output)) -> codec.Codec(Outcome(output)) {
  codec.union({
    use answer <- codec.variant("answer", answer_codec(output), fn(answer) {
      answer
    })
    use refusal <- codec.variant("refusal", codec.string(), Refusal)
    use limited <- codec.variant(
      "output_limited",
      codec.string(),
      OutputLimited,
    )
    codec.match(fn(outcome) {
      case outcome {
        Answer(..) -> answer(outcome)
        Refusal(reason) -> refusal(reason)
        OutputLimited(partial) -> limited(partial)
      }
    })
  })
}

/// An `Answer` as its original JSON text, checked against the output codec
/// in both directions. `encode_answer` reads the text back itself, so this is
/// a `custom` codec: `try_map` would decode the answer a second time.
fn answer_codec(output: codec.Codec(output)) -> codec.Codec(Outcome(output)) {
  codec.custom(
    encode: fn(outcome) {
      case outcome {
        Answer(value, raw) ->
          encode_answer(output, value, raw)
          |> result.map(value.String)
          |> result.map_error(codec.encode_failure)
        Refusal(_) | OutputLimited(_) ->
          Error(codec.encode_failure("not an answer"))
      }
    },
    decode: fn(saved) {
      use raw <- result.try(codec.decode(codec.string(), saved))
      decode_answer(output, raw) |> result.map_error(codec.decode_failure)
    },
    schema: None,
  )
}

fn decode_answer(
  output: codec.Codec(output),
  raw: String,
) -> Result(Outcome(output), String) {
  codec.decode_json(output, raw)
  |> result.map(fn(value) { Answer(value, raw) })
  |> result.map_error(codec.describe_decode_error)
}

/// The original JSON, provided the native value encodes as that JSON does.
fn encode_answer(
  output: codec.Codec(output),
  value: output,
  raw: String,
) -> Result(String, String) {
  use encoded <- result.try(
    codec.encode(output, value) |> result.map_error(codec.describe_encode_error),
  )
  use restored <- result.try(
    codec.decode_json(output, raw)
    |> result.map_error(codec.describe_decode_error),
  )
  use restored <- result.try(
    codec.encode(output, restored)
    |> result.map_error(codec.describe_encode_error),
  )
  case encoded == restored {
    True -> Ok(raw)
    False -> Error("answer differs from original output JSON")
  }
}

/// The three counts a `fabric.graph.llm.v2` receipt holds. A provider's
/// thought and cache counts are not stored, so a decoded usage has none.
fn usage_codec() -> codec.Codec(message.Usage) {
  use <- codec.record
  use input_tokens <- codec.field("input_tokens", codec.int(), get: fn(usage) {
    usage.input_tokens
  })
  use output_tokens <- codec.field("output_tokens", codec.int(), get: fn(usage) {
    usage.output_tokens
  })
  use total_tokens <- codec.field("total_tokens", codec.int(), get: fn(usage) {
    usage.total_tokens
  })
  codec.build(fn(row) {
    message.Usage(
      input_tokens: input_tokens(row),
      output_tokens: output_tokens(row),
      total_tokens: total_tokens(row),
      thought_tokens: None,
      cache_read_tokens: None,
      cache_write_tokens: None,
    )
  })
}

/// The `fabric.graph.llm.v1` receipt, read only:
/// `[format, [model, [[tag, text], usage]]]` with `usage` either `null` or
/// `[input, [output, total]]`.
fn legacy_receipt_fields(
  output: codec.Codec(output),
) -> codec.Codec(Receipt(output)) {
  let counts = codec.pair(codec.int(), codec.pair(codec.int(), codec.int()))
  codec.pair(
    codec.string(),
    codec.pair(
      codec.string(),
      codec.pair(
        codec.pair(codec.string(), codec.string()),
        codec.nullable(counts),
      ),
    ),
  )
  |> codec.try_map(
    decode: fn(saved) {
      let #(format, #(model, #(#(tag, text), usage))) = saved
      use Nil <- result.try(case format {
        "fabric.graph.llm.v1" -> Ok(Nil)
        _ -> Error("unsupported LLM receipt format")
      })
      use outcome <- result.try(case tag {
        "answer" -> decode_answer(output, text)
        "refusal" -> Ok(Refusal(text))
        "output_limited" -> Ok(OutputLimited(text))
        _ -> Error("unknown LLM receipt outcome")
      })
      let usage =
        option.map(usage, fn(counts) {
          let #(input, #(generated, total)) = counts
          message.Usage(
            input_tokens: input,
            output_tokens: generated,
            total_tokens: total,
            thought_tokens: None,
            cache_read_tokens: None,
            cache_write_tokens: None,
          )
        })
      checked_receipt(Receipt(model, outcome, usage))
    },
    encode: fn(_) { Error("fabric.graph.llm.v1 receipts are read only") },
  )
}

fn check_receipt(receipt: Receipt(output)) -> Result(Nil, String) {
  use Nil <- result.try(case string.trim(receipt.model) {
    "" -> Error("invalid requested model")
    trimmed if trimmed == receipt.model -> Ok(Nil)
    _ -> Error("noncanonical requested model")
  })
  case receipt.usage {
    Some(message.Usage(
      input_tokens: input,
      output_tokens: output,
      total_tokens: total,
      ..,
    ))
      if input < 0 || output < 0 || total < 0
    -> Error("negative provider usage")
    Some(_) | None -> Ok(Nil)
  }
}
