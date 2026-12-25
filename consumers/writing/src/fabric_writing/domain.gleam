//// Application values and codecs. No credential or live handle is retained.

import gleam/option.{None}
import json/blueprint/codec

pub type Brief {
  Brief(source_path: String, instructions: String)
}

pub type Text {
  Text(source: String, brief: String, body: String)
}

pub type Draft {
  Draft(text: Text, generation: Int)
}

pub type Stage {
  Generating
  Reviewing
  Publishing
}

pub type State {
  Loading(Brief)
  Working(Stage, Draft)
}

pub type Decision {
  Approve
  Revise
  Reject
}

pub type Artifact {
  Artifact(path: String, sha256: String)
}

pub type Outcome {
  Published(Artifact)
  Rejected
  RevisionLimit
}

pub fn brief_codec() -> codec.Codec(Brief) {
  use <- codec.record
  use source_path <- codec.field("source_path", codec.string(), get: fn(v) {
    v.source_path
  })
  use instructions <- codec.field("instructions", codec.string(), get: fn(v) {
    v.instructions
  })
  codec.build(fn(row) {
    Brief(source_path: source_path(row), instructions: instructions(row))
  })
}

pub fn text_codec() -> codec.Codec(Text) {
  use <- codec.record
  use source <- codec.field("source", codec.string(), get: fn(v) { v.source })
  use brief <- codec.field("brief", codec.string(), get: fn(v) { v.brief })
  use body <- codec.field("body", codec.string(), get: fn(v) { v.body })
  codec.build(fn(row) {
    Text(source: source(row), brief: brief(row), body: body(row))
  })
}

pub fn draft_codec() -> codec.Codec(Draft) {
  // Build the composed codec inside the callbacks so copying an operation into
  // its task does not repeatedly copy nested combinator environments.
  codec.custom(
    encode: fn(v) { codec.encode(draft_fields(), v) },
    decode: fn(v) { codec.decode(draft_fields(), v) },
    schema: None,
    placeholder: Draft(Text("", "", ""), 0),
  )
}

fn draft_fields() -> codec.Codec(Draft) {
  use <- codec.record
  use text <- codec.field("text", text_codec(), get: fn(v) { v.text })
  use generation <- codec.field(
    "generation",
    codec.integer_between(0, 3),
    get: fn(v) { v.generation },
  )
  codec.build(fn(row) { Draft(text: text(row), generation: generation(row)) })
}

pub fn body_codec() -> codec.Codec(String) {
  let body =
    codec.string()
    |> codec.describe(
      "The complete draft, using only facts in the supplied source.",
    )
  use <- codec.record
  use body <- codec.field("body", body, get: fn(body) { body })
  codec.build(body)
}

pub fn decision_codec() -> codec.Codec(Decision) {
  let decision =
    codec.string_enum([
      #("approve", Approve),
      #("revise", Revise),
      #("reject", Reject),
    ])
  use <- codec.record
  use decision <- codec.field("decision", decision, get: fn(decision) {
    decision
  })
  codec.build(decision)
}

pub fn decision_text(decision: Decision) -> String {
  case decision {
    Approve -> "approve"
    Revise -> "revise"
    Reject -> "reject"
  }
}

pub fn artifact_codec() -> codec.Codec(Artifact) {
  use <- codec.record
  use path <- codec.field("path", codec.string(), get: fn(v) { v.path })
  use sha256 <- codec.field("sha256", codec.string(), get: fn(v) { v.sha256 })
  codec.build(fn(row) { Artifact(path: path(row), sha256: sha256(row)) })
}

pub fn state_codec() -> codec.Codec(State) {
  codec.custom(
    encode: fn(v) { codec.encode(state_fields(), v) },
    decode: fn(v) { codec.decode(state_fields(), v) },
    schema: None,
    placeholder: Loading(Brief("", "")),
  )
}

fn stage_codec() -> codec.Codec(Stage) {
  codec.string_enum([
    #("generate", Generating),
    #("review", Reviewing),
    #("publish", Publishing),
  ])
}

fn state_fields() -> codec.Codec(State) {
  codec.union({
    use loading <- codec.variant("loading", brief_codec(), Loading)
    use working <- codec.variant(
      "working",
      codec.pair(stage_codec(), draft_codec()),
      fn(pair) { Working(pair.0, pair.1) },
    )
    codec.match(fn(state) {
      case state {
        Loading(brief) -> loading(brief)
        Working(stage, draft) -> working(#(stage, draft))
      }
    })
  })
}

pub fn outcome_codec() -> codec.Codec(Outcome) {
  codec.union({
    use published <- codec.variant("published", artifact_codec(), Published)
    use stopped <- codec.variant(
      "stopped",
      codec.string_enum([
        #("rejected", Rejected),
        #("revision_limit", RevisionLimit),
      ]),
      fn(outcome) { outcome },
    )
    codec.match(fn(outcome) {
      case outcome {
        Published(artifact) -> published(artifact)
        Rejected | RevisionLimit -> stopped(outcome)
      }
    })
  })
}

pub fn prompt(draft: Draft) -> String {
  let assert Ok(encoded) = codec.encode_json(draft_fields(), draft)
  encoded
}
