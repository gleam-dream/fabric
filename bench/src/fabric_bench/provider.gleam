//// Live provider models, and the recording and replay of their HTTP
//// exchanges as HTTP Gun cassettes.
////
//// A recording client removes the credential headers (`x-goog-api-key`,
//// `authorization`, `x-api-key` among them) and replaces credential query
//// parameters such as `key`, so a cassette holds no key. HTTP Gun's
//// redaction also replaces request body fields with credential-like names;
//// a playback client redacts the live request the same way before
//// comparing, so replay still matches. The bench's requests carry no such
//// field (the `lua` tool's input is `source`), so a replay compares every
//// request body whole, the model's Lua included.
//// Response bodies are stored as received (`request_fields_only`): a
//// model's reply is never altered, so a replay hands the run exactly what
//// the provider sent. Replay answers from the cassette with a playback
//// client that never opens a connection and fails a request that does not
//// match the next recorded one.

import fabric/llm
import fabric/model
import gleam/list
import gleam/result
import gleam/time/duration
import http_gun
import http_gun/cassette
import http_gun/config as http_config
import http_gun/redaction
import http_gun/testing as http_testing
import llm_wire
import llm_wire/anthropic
import llm_wire/generation
import llm_wire/google
import llm_wire/limit.{type Limit}
import llm_wire/openai

pub type Provider {
  Google
  OpenAI
  Anthropic
}

pub fn parse(text: String) -> Result(Provider, Nil) {
  case text {
    "google" -> Ok(Google)
    "openai" -> Ok(OpenAI)
    "anthropic" -> Ok(Anthropic)
    _ -> Error(Nil)
  }
}

/// The environment variable that holds a provider's key.
pub fn key_variable(provider: Provider) -> String {
  case provider {
    Google -> "GEMINI_API_KEY"
    OpenAI -> "OPENAI_API_KEY"
    Anthropic -> "ANTHROPIC_API_KEY"
  }
}

/// The model a provider runs unless another is named.
pub fn default_model(provider: Provider) -> String {
  case provider {
    Google -> gemini.model
    OpenAI -> "gpt-5.1"
    Anthropic -> anthropic_recording.model
  }
}

/// A provider and model whose cassettes are committed and replayed, and
/// the folder under the cassette directory that holds them.
pub type Recording {
  Recording(provider: Provider, model: String, folder: String)
}

/// The Gemini cassettes, at the top of the cassette directory.
pub const gemini = Recording(Google, "gemini-4-neon", "")

/// The Anthropic cassettes, recorded with the default five-minute prompt
/// cache, so they replay the cache marks Fabric sends.
pub const anthropic_recording =
  Recording(Anthropic, "claude-sonnet-5-5", "anthropic")

/// Every recording the replay tests use.
pub const recordings = [gemini, anthropic_recording]

/// The recording of `model` on `provider`.
pub fn recording(provider: Provider, model: String) -> Result(Recording, Nil) {
  list.find(recordings, fn(recording) {
    recording.provider == provider && recording.model == model
  })
}

/// The path of `cassette` of `recording` under `directory`.
pub fn cassette_path(
  directory: String,
  recording: Recording,
  cassette: String,
) -> String {
  case recording.folder {
    "" -> directory <> "/" <> cassette
    folder -> directory <> "/" <> folder <> "/" <> cassette
  }
}

/// llm_wire's limits raised for a long refund desk: a reply may batch more
/// than 64 tool calls, and a full-transcript request may pass 1 MiB. Only
/// `dev/bench-live --raise-limits` applies them; every other run, the
/// replays included, keeps llm_wire's defaults.
pub const raised_limits = [
  #(limit.ActiveBlocks, 256),
  #(limit.RequestBytes, 8_388_608),
]

/// A model of `provider` over `client`, with llm_wire's defaults but for
/// `limits`. Recording, live and replayed runs build it alike, so a replay
/// sends the requests the recording made.
pub fn model(
  client: http_gun.Client,
  provider: Provider,
  key: String,
  model_id: String,
  limits: List(#(Limit, Int)),
) -> model.Model {
  let config = case provider {
    Google -> google.new(key) |> google.config
    OpenAI -> openai.new(key) |> openai.config
    Anthropic -> anthropic.new(key) |> anthropic.config
  }
  let config =
    config
    |> llm_wire.with_call_timeout(duration.seconds(300))
    |> llm_wire.with_first_token_timeout(llm_wire.After(duration.seconds(120)))
    |> llm_wire.with_idle_timeout(llm_wire.After(duration.seconds(120)))
  let config =
    list.fold(limits, config, fn(config, raised) {
      llm_wire.with_limit(config, raised.0, raised.1)
    })
  let settings = generation.default() |> generation.with_max_tokens(16_384)
  llm.configured_model(client, config, model_id, settings)
}

/// A live client.
pub fn live() -> Result(http_gun.Client, String) {
  http_gun.start(http())
  |> result.replace_error("the HTTP client did not start")
}

/// The HTTP settings of every client the bench starts: http_gun's defaults
/// with request bodies up to 8 MiB. llm_wire checks a request's size
/// before it reaches the client, at 1 MiB unless the run raises its limits
/// (`raised_limits`), so only a raised run sends more.
pub fn http() -> http_config.Config {
  http_config.default()
  |> http_config.with_max_request_body_bytes(8_388_608)
}

/// What cassettes never store: credential headers and query parameters,
/// and credential-like request fields, never a response's content.
fn recording_config() -> http_config.Config {
  http()
  |> http_config.with_redaction(
    redaction.default() |> redaction.request_fields_only,
  )
}

/// A live client that records its exchanges to `path`, replacing it.
pub fn record(path: String) -> Result(cassette.Recorded, String) {
  cassette.record(
    recording_config(),
    path,
    cassette.options()
      |> cassette.with_max_bytes(max_cassette_bytes)
      |> cassette.replace_existing,
  )
  |> result.map_error(cassette.describe_record_error)
}

/// Publishes a recording once its requests have finished.
pub fn finish(recorded: cassette.Recorded) -> Result(String, String) {
  let published =
    cassette.finish(recorded.recording, duration.seconds(30))
    |> result.map_error(cassette.describe_finish_error)
  http_gun.stop(recorded.client)
  published
}

/// An offline client that answers from the cassette at `path`.
pub fn replay(path: String) -> Result(http_gun.Client, String) {
  use script <- result.try(
    cassette.load(path, max_cassette_bytes)
    |> result.map_error(cassette.describe_error),
  )
  http_testing.playback(script, recording_config())
  |> result.replace_error("the playback client did not start")
}

/// The key a replayed model sends. Recordings drop the key header, so any
/// value matches.
pub const replay_key = "replay-without-credentials"

const max_cassette_bytes = 16_777_216
