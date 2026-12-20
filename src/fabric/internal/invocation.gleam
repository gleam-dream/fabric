//// What one erased tool invocation reports, and the canonical model-visible
//// encoding of failures.

import fabric/image.{type Image}
import gleam/json
import json/blueprint/value

pub type Outcome {
  /// The handler succeeded; `content` is the encoded output and `images`
  /// the images it returned beside it.
  Returned(content: String, images: List(Image))
  /// A typed failure the model may see; `content` is already encoded.
  FailedVisibly(content: String)
  /// The effect may or may not have happened.
  EffectUncertain(evidence: String)
  /// The arguments no longer decode, or the tool is not registered.
  /// Admission checks both first, so this means the tool changed between
  /// admission and start: a host failure, never shown to the model.
  ArgumentsRejected(detail: String)
  /// The handler returned a value its output codec cannot encode.
  OutputUnencodable(detail: String)
}

/// The member a model-visible failure is written under.
const error_key = "error"

/// The member an unconfirmed reconciliation is written under.
const unconfirmed_key = "unconfirmed"

/// `{"error": message}`: the one encoding for every model-visible failure.
pub fn error_content(message: String) -> String {
  marked(error_key, message)
}

/// `{"unconfirmed": note}`: a reconciliation whose effect is still unknown.
pub fn unconfirmed_content(note: String) -> String {
  marked(unconfirmed_key, note)
}

/// An object whose one member, `key`, holds `text`.
fn marked(key: String, text: String) -> String {
  json.to_string(json.object([#(key, json.string(text))]))
}

/// What `error_content` or `unconfirmed_content` wrote.
pub type NoAnswer {
  Failure(message: String)
  Unconfirmed(note: String)
}

/// Reads `content` as what `error_content` or `unconfirmed_content` writes:
/// an object whose one member is the failure's or the note's, holding text.
/// `Error` for anything else, an object with another member or a member
/// that is not text included. The writers above and this reader share
/// their member names, so the two cannot drift.
///
/// The content is a stored result or a person's reconciliation, which no
/// byte limit bounds, so none is applied. Both forms nest one level, so
/// the parse admits one level: a deeper document is refused before a value
/// is built.
pub fn no_answer(content: String) -> Result(NoAnswer, Nil) {
  case value.parse(content, value.unlimited() |> value.with_max_depth(1)) {
    Ok(value.Object([#(key, value.String(text))])) if key == error_key ->
      Ok(Failure(text))
    Ok(value.Object([#(key, value.String(text))])) if key == unconfirmed_key ->
      Ok(Unconfirmed(text))
    _ -> Error(Nil)
  }
}

/// `{"error": kind, "detail": detail}` for failures Fabric itself reports.
pub fn error_detail_content(kind: String, detail: String) -> String {
  json.to_string(
    json.object([
      #("error", json.string(kind)),
      #("detail", json.string(detail)),
    ]),
  )
}
