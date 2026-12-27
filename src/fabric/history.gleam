//// Lossless JSON storage for application-owned message history.
////
//// Compose `codec()` into application records, or use Blueprint's
//// `encode_json` and `decode_json` directly. Storage and transaction ownership
//// remain with the application. This format is independent of Fabric's
//// execution records.

import fabric/internal/run_id
import fabric/internal/tool_call
import fabric/media
import fabric/model
import fabric/run
import gleam/list
import gleam/option.{type Option}
import gleam/result
import json/blueprint/codec

/// The envelope's format: `fabric.history.v2` adds the stubs and
/// condensations of a view (`model.ElidedResultMessage`,
/// `model.CondensedMessage`), `fabric.history.v3` status lines
/// (`model.StatusLine`), and `fabric.history.v4` the media of a tool
/// result (`model.ToolResultMessage` with media).
type Format {
  V1
  V2
  V3
  V4
}

/// Encodes any ordered message list, including empty lists and partial
/// generated suffixes, in the lowest format that holds it: a
/// `fabric.history.v4` envelope when a tool result holds media, a
/// `fabric.history.v3` envelope when it holds a status line, a
/// `fabric.history.v2` envelope when it holds the stubs or condensations
/// of a view, and otherwise the `fabric.history.v1` envelope that Fabric
/// wrote before views, which every earlier release reads. All four are
/// read. Decoding restores every field
/// without interpreting opaque strings or normalizing arguments. `None` and
/// `Some("")` remain distinct; a stub or condensation names its run, the
/// result's handle in that run's view (exchange and result, each at least
/// 1) and its size in tokens (at least 0). A `fabric.history.v1` envelope
/// that holds a stub or a condensation is refused, and a `fabric.history.v1`
/// or `fabric.history.v2` envelope that holds a status line, and an envelope
/// before `fabric.history.v4` that holds a tool result with media. A tool
/// result with media is the `tool_result_with_media` message, whose
/// media each hold a `mime_type`, a `file_name` (null for an image) and
/// base64 `data`; one without media
/// stays a `tool_result`.
///
/// Objects are closed and all fields are required; absent replay metadata is
/// explicit `null`. Unknown fields, unsupported formats and malformed values
/// return Blueprint decoding errors. Blueprint's configurable JSON parsing
/// limits apply. Use `input.new` separately to validate restored history for
/// admission; restoration itself grants no execution authority.
pub fn codec() -> codec.Codec(List(model.Message)) {
  codec.map(
    envelope_codec(),
    decode: fn(envelope) { envelope.1 },
    encode: fn(messages) { #(format_of(messages), messages) },
  )
}

fn envelope_codec() -> codec.Codec(#(Format, List(model.Message))) {
  use <- codec.record
  use format <- codec.field(
    "format",
    codec.string_enum([
      #("fabric.history.v1", V1),
      #("fabric.history.v2", V2),
      #("fabric.history.v3", V3),
      #("fabric.history.v4", V4),
    ]),
    get: fn(envelope: #(Format, List(model.Message))) { envelope.0 },
  )
  use messages <- codec.field(
    "messages",
    codec.list(message_codec()),
    get: fn(envelope: #(Format, List(model.Message))) { envelope.1 },
  )
  codec.build(fn(row) { #(format(row), messages(row)) })
  |> codec.verify(at: "messages", check: fn(envelope) {
    format_holds(envelope.0, envelope.1)
  })
}

/// The lowest format that holds the messages.
fn format_of(messages: List(model.Message)) -> Format {
  case
    list.any(messages, has_media),
    list.any(messages, is_status),
    list.any(messages, of_view)
  {
    True, _, _ -> V4
    False, True, _ -> V3
    False, False, True -> V2
    False, False, False -> V1
  }
}

fn of_view(message: model.Message) -> Bool {
  case message {
    model.ElidedResultMessage(..) | model.CondensedMessage(..) -> True
    model.UserMessage(_)
    | model.AssistantMessage(_)
    | model.ToolResultMessage(..)
    | model.StatusLine(_) -> False
  }
}

fn has_media(message: model.Message) -> Bool {
  case message {
    model.ToolResultMessage(media: [_, ..], ..) -> True
    _ -> False
  }
}

fn is_status(message: model.Message) -> Bool {
  case message {
    model.StatusLine(_) -> True
    _ -> False
  }
}

fn format_holds(
  format: Format,
  messages: List(model.Message),
) -> Result(Nil, String) {
  case
    format,
    list.any(messages, of_view),
    list.any(messages, is_status),
    list.any(messages, has_media)
  {
    V1, True, _, _ ->
      Error("a view's stubs and condensations require format fabric.history.v2")
    V1, _, True, _ | V2, _, True, _ ->
      Error("a status line requires format fabric.history.v3")
    V1, _, _, True | V2, _, _, True | V3, _, _, True ->
      Error("a tool result's media require format fabric.history.v4")
    _, _, _, _ -> Ok(Nil)
  }
}

fn message_codec() -> codec.Codec(model.Message) {
  codec.union({
    use user <- codec.variant("user", codec.string(), model.UserMessage)
    use assistant <- codec.variant(
      "assistant",
      turn_codec(),
      model.AssistantMessage,
    )
    use tool_result <- codec.variant("tool_result", result_codec(), fn(r) {
      model.ToolResultMessage(r.0, r.1, [])
    })
    use with_media <- codec.variant(
      "tool_result_with_media",
      media_result_codec(),
      fn(r) { model.ToolResultMessage(r.0, r.1, r.2) },
    )
    use elided <- codec.variant("elided_result", elided_codec(), fn(e) {
      model.ElidedResultMessage(e.0, e.1)
    })
    use condensed <- codec.variant("condensed", condensed_codec(), fn(c) {
      model.CondensedMessage(c.0, c.1, c.2)
    })
    use status_line <- codec.variant(
      "status_line",
      codec.string(),
      model.StatusLine,
    )
    codec.match(fn(message) {
      case message {
        model.UserMessage(text) -> user(text)
        model.AssistantMessage(turn) -> assistant(turn)
        model.ToolResultMessage(id, content, []) -> tool_result(#(id, content))
        model.ToolResultMessage(id, content, media) ->
          with_media(#(id, content, media))
        model.ElidedResultMessage(id, retained) -> elided(#(id, retained))
        model.CondensedMessage(id, summary, results) ->
          condensed(#(id, summary, results))
        model.StatusLine(text) -> status_line(text)
      }
    })
  })
}

fn elided_codec() -> codec.Codec(#(String, model.Retained)) {
  use <- codec.record
  use id <- codec.field("call_id", codec.string(), get: fn(e) { e.0 })
  use retained <- codec.field("retained", retained_codec(), get: fn(e) { e.1 })
  codec.build(fn(row) { #(id(row), retained(row)) })
}

fn condensed_codec() -> codec.Codec(#(String, String, List(model.Retained))) {
  use <- codec.record
  use id <- codec.field("call_id", codec.string(), get: fn(c) { c.0 })
  use summary <- codec.field("summary", codec.string(), get: fn(c) { c.1 })
  use results <- codec.field(
    "results",
    codec.list(retained_codec()),
    get: fn(c) { c.2 },
  )
  codec.build(fn(row) { #(id(row), summary(row), results(row)) })
}

const largest = 9_007_199_254_740_991

fn retained_codec() -> codec.Codec(model.Retained) {
  use <- codec.record
  use run <- codec.field(
    "run",
    codec.string()
      |> codec.try_map(
        decode: fn(text) {
          run.parse_id(text) |> result.replace_error("not a run id")
        },
        encode: fn(id) { Ok(run_id.to_string(id)) },
      ),
    get: fn(r: model.Retained) { r.run },
  )
  use exchange <- codec.field(
    "exchange",
    codec.integer_between(1, largest),
    get: fn(r: model.Retained) { r.exchange },
  )
  use result <- codec.field(
    "result",
    codec.integer_between(1, largest),
    get: fn(r: model.Retained) { r.result },
  )
  use tokens <- codec.field(
    "tokens",
    codec.integer_between(0, largest),
    get: fn(r: model.Retained) { r.tokens },
  )
  codec.build(fn(row) {
    model.Retained(
      run: run(row),
      exchange: exchange(row),
      result: result(row),
      tokens: tokens(row),
    )
  })
}

fn turn_codec() -> codec.Codec(model.AssistantTurn) {
  use <- codec.record
  use text <- codec.field("text", codec.string(), get: fn(t) { t.text })
  use calls <- codec.field("calls", codec.list(call_codec()), get: fn(t) {
    t.calls
  })
  use data <- codec.field(
    "data",
    codec.nullable(provider_data_codec()),
    get: fn(t) { t.data },
  )
  codec.build(fn(row) { model.AssistantTurn(text(row), calls(row), data(row)) })
}

fn call_codec() -> codec.Codec(model.ToolCall) {
  use <- codec.record
  use id <- codec.field("id", codec.string(), get: fn(c) { c.id })
  use name <- codec.field("name", codec.string(), get: fn(c) { c.name })
  use arguments_json <- codec.field(
    "arguments_json",
    codec.string(),
    get: fn(c) { c.arguments_json },
  )
  use provider_id <- codec.field(
    "provider_id",
    codec.nullable(codec.string()),
    get: fn(c) { c.provider_id },
  )
  use provider_state <- codec.field(
    "provider_state",
    codec.nullable(codec.string()),
    get: fn(c) { c.provider_state },
  )
  // Construct every field explicitly so model evolution requires a format review.
  codec.build(fn(row) {
    tool_call.ToolCall(
      id(row),
      name(row),
      arguments_json(row),
      provider_id(row),
      provider_state(row),
    )
  })
}

fn provider_data_codec() -> codec.Codec(model.ProviderData) {
  use <- codec.record
  use format <- codec.field("format", codec.string(), get: fn(d) { d.format })
  use value <- codec.field("value", codec.string(), get: fn(d) { d.value })
  codec.build(fn(row) { model.ProviderData(format(row), value(row)) })
}

fn result_codec() -> codec.Codec(#(String, String)) {
  use <- codec.record
  use id <- codec.field("call_id", codec.string(), get: fn(r) { r.0 })
  use content <- codec.field("content", codec.string(), get: fn(r) { r.1 })
  codec.build(fn(row) { #(id(row), content(row)) })
}

fn media_result_codec() -> codec.Codec(#(String, String, List(media.Media))) {
  use <- codec.record
  use id <- codec.field("call_id", codec.string(), get: fn(r) { r.0 })
  use content <- codec.field("content", codec.string(), get: fn(r) { r.1 })
  use media <- codec.field("media", codec.list(media_codec()), get: fn(r) {
    r.2
  })
  codec.build(fn(row) { #(id(row), content(row), media(row)) })
}

fn media_codec() -> codec.Codec(media.Media) {
  let fields = {
    use <- codec.record
    use mime_type <- codec.field(
      "mime_type",
      codec.string(),
      get: fn(m: #(String, Option(String), String)) { m.0 },
    )
    use file_name <- codec.field(
      "file_name",
      codec.nullable(codec.string()),
      get: fn(m: #(String, Option(String), String)) { m.1 },
    )
    use data <- codec.field(
      "data",
      codec.string(),
      get: fn(m: #(String, Option(String), String)) { m.2 },
    )
    codec.build(fn(row) { #(mime_type(row), file_name(row), data(row)) })
  }
  // A `Media` is opaque and always restores from what it holds, and its data
  // can be megabytes, so writing does not read it back as `try_map` would.
  codec.custom(
    encode: fn(item) {
      codec.encode(fields, #(
        media.mime_type(item),
        media.file_name(item),
        media.base64(item),
      ))
    },
    decode: fn(saved) {
      use m <- result.try(codec.decode(fields, saved))
      media.restore(m.0, m.1, m.2)
      |> result.replace_error(codec.decode_failure("malformed media"))
    },
    schema: option.from_result(codec.schema(fields)),
  )
}
