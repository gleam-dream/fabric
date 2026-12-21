//// The representation behind `fabric/tool.Definition` and
//// `fabric/tool.Tool`, and what the runtime reads from a tool.
////
//// A tool is generic over the call it answers and the refusal of a late
//// settlement, so that `fabric/tool` can define `Call` and `SettleError`
//// and still alias this type: `tool.Tool(context)` is
//// `Tool(context, tool.Call, tool.SettleError)`.

import fabric/internal/invocation.{type Outcome}
import fabric/media.{type Media}
import fabric/model.{type ToolCall}
import fabric/run.{type DefinitionId, type Timeout}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import json/blueprint/codec.{type Codec}
import json/blueprint/value

pub opaque type Definition(input, output) {
  Definition(
    name: String,
    description: String,
    input: Codec(input),
    output: Codec(output),
  )
}

pub fn define(
  name: String,
  description: String,
  input: Codec(input),
  output: Codec(output),
) -> Definition(input, output) {
  Definition(name, description, input, output)
}

pub fn definition_name(definition: Definition(input, output)) -> String {
  definition.name
}

pub fn definition_input(definition: Definition(input, output)) -> Codec(input) {
  definition.input
}

pub fn definition_output(
  definition: Definition(input, output),
) -> Codec(output) {
  definition.output
}

/// How the runtime receives one invocation's late settlement, with the
/// summary a refusal is observed with.
pub type Late(refusal) =
  fn(Outcome, String) -> Result(Nil, refusal)

pub opaque type Tool(context, call, refusal) {
  Tool(
    name: String,
    description: String,
    input_schema: Result(codec.Schema, codec.SchemaError),
    check: fn(String) -> Result(Nil, String),
    invoke: fn(context, call, String, Late(refusal)) -> Outcome,
    kind: Kind,
    /// For a tool bound with `bind_settling`: how long a stopped run waits
    /// for its settlement.
    settles_within: Option(Duration),
    /// This tool's own body timeout (`with_timeout`); `None`: the agent's
    /// `tool_timeout`.
    timeout: Option(Timeout),
    /// For a replayable tool (`with_replay`): how many times its body may
    /// start in all.
    replay: Option(Int),
    /// For a read (`fabric/tool.read`): the arguments as the run compares
    /// them, decoded with the input codec and encoded again; `Error` when
    /// they do not decode.
    recall: Option(fn(String) -> Result(String, Nil)),
    /// The schema of the tool's output, as its output codec gives it.
    output_schema: Result(codec.Schema, codec.SchemaError),
    /// Whether the model may call the tool (it is declared), and whether
    /// a tool body may (`fabric/tool.callable_from`); only a read may be
    /// called from a body.
    direct: Bool,
    from_code: Bool,
    /// Renders the tool's description from the reads its run's tool bodies
    /// may call (`fabric/tool.describing_reads`).
    describe: Option(fn(List(CodeRead)) -> String),
    /// Names the code this tool runs keeps for itself beside the reads it
    /// may call (`fabric/tool.reserving_read_names`).
    reserved: List(String),
    /// Whether its handler returns media beside its output
    /// (`fabric/tool.bind_with_media`).
    media: Bool,
  )
}

/// A read a tool body may call (`fabric/tool.call_reads`): its name, its
/// description and the schemas of its input and output.
pub type CodeRead {
  CodeRead(
    name: String,
    description: String,
    input: codec.Schema,
    output: codec.Schema,
  )
}

/// Whether a tool runs a handler or starts a sub-agent run (see
/// `agent.with_sub_agent`).
pub type Kind {
  Handler
  Delegation(
    agent: DefinitionId,
    /// Decodes the arguments and builds the sub-agent's prompt.
    prompt: fn(String) -> Result(String, String),
    /// The sub-agent's outcome as this call's result.
    settle: fn(run.Outcome(String)) -> Outcome,
  )
}

/// A tool that runs a handler: `invoke` decodes the arguments itself.
pub fn handler(
  definition: Definition(input, output),
  invoke: fn(context, call, String, Late(refusal)) -> Outcome,
  settles_within: Option(Duration),
) -> Tool(context, call, refusal) {
  let Definition(name:, description:, input:, output:) = definition
  Tool(
    name:,
    description:,
    input_schema: codec.schema(input),
    check: checker(input),
    invoke:,
    kind: Handler,
    settles_within:,
    timeout: None,
    replay: None,
    recall: None,
    output_schema: codec.schema(output),
    direct: True,
    from_code: True,
    describe: None,
    reserved: [],
    media: False,
  )
}

/// A tool whose call starts a sub-agent run of `agent` (see
/// `agent.with_sub_agent`): `prompt` builds the sub-agent's prompt from the
/// decoded input, and `output` reads a completed sub-agent's stored answer
/// as this call's output (an `Error` is a definite failure the model sees).
/// Any other outcome is a definite failure that names it.
pub fn delegation(
  definition: Definition(input, output),
  agent: DefinitionId,
  prompt: fn(input) -> String,
  output parse: fn(String) -> Result(output, String),
) -> Tool(context, call, refusal) {
  let Definition(name:, description:, input:, output:) = definition
  Tool(
    name:,
    description:,
    input_schema: codec.schema(input),
    check: checker(input),
    settles_within: None,
    timeout: None,
    replay: None,
    recall: None,
    output_schema: codec.schema(output),
    direct: True,
    from_code: True,
    describe: None,
    reserved: [],
    media: False,
    invoke: fn(_, _, _, _) {
      invocation.ArgumentsRejected(
        "a delegation starts a run; it is not invoked",
      )
    },
    kind: Delegation(
      agent:,
      prompt: fn(arguments) {
        codec.decode_json(input, arguments)
        |> result.map(prompt)
        |> result.map_error(codec.describe_decode_error)
      },
      settle: fn(outcome) { delegated(outcome, parse, output) },
    ),
  )
}

/// A sub-agent's end as its delegation's result: a completed answer parsed
/// by `parse`, or a definite failure that names how the sub-agent ended.
fn delegated(
  outcome: run.Outcome(String),
  parse: fn(String) -> Result(output, String),
  output: Codec(output),
) -> Outcome {
  let explain = fn(message) {
    invocation.FailedVisibly(invocation.error_content(message))
  }
  case outcome {
    run.Completed(text) ->
      case parse(text) {
        Ok(value) -> encode(output, value)
        Error(message) ->
          explain("the sub-agent's answer is invalid: " <> message)
      }
    run.AnswerInvalid(reason:, ..) ->
      explain("the sub-agent's answer is invalid: " <> reason)
    run.Refused(reason) -> explain("the sub-agent refused: " <> reason)
    run.OutputLimited(_) ->
      explain("the sub-agent's answer exceeded its output limit")
    run.BudgetExhausted(run.TurnLimit(limit)) ->
      explain(
        "the sub-agent used its " <> int.to_string(limit) <> " model turns",
      )
    run.BudgetExhausted(run.TokenLimit(limit, _)) ->
      explain(
        "the sub-agent used its budget of " <> int.to_string(limit) <> " tokens",
      )
    run.BudgetExhausted(run.FamilyLimit(_)) ->
      explain("the sub-agent reached its shared family budget")
    run.BudgetUnverifiable(_) ->
      explain("the sub-agent's token budget could not be enforced")
    run.Cancelled -> explain("the sub-agent was cancelled")
    run.Failed(_) -> explain("the sub-agent failed")
    // A live delegation never maps a handover: the parent hands its own
    // delegation over instead (`controller.child_ended`). This is what a
    // finished parent's settlement from stored child evidence records.
    run.HandedOver(tool:, ..) ->
      explain("the sub-agent handed its call of " <> tool <> " over")
  }
}

/// `value` encoded with `output`, as a returned result.
pub fn encode(output: Codec(output), value: output) -> Outcome {
  encode_with_media(output, value, [])
}

/// `value` encoded with `output`, returned with `media` beside it.
pub fn encode_with_media(
  output: Codec(output),
  value: output,
  media: List(Media),
) -> Outcome {
  case codec.encode_json(output, value) {
    Ok(content) -> invocation.Returned(content, media)
    Error(error) ->
      invocation.OutputUnencodable(codec.describe_encode_error(error))
  }
}

fn checker(input: Codec(input)) -> fn(String) -> Result(Nil, String) {
  fn(arguments) {
    codec.decode_json(input, arguments)
    |> result.replace(Nil)
    |> result.map_error(codec.describe_decode_error)
  }
}

/// A call to `definition` with `input` encoded by its input codec; the
/// public form is `fabric/testing.call`.
pub fn call(
  definition: Definition(input, output),
  id: String,
  input: input,
) -> Result(ToolCall, codec.EncodeError) {
  use arguments <- result.map(codec.encode_json(definition.input, input))
  model.tool_call(id:, name: definition.name, arguments_json: arguments)
}

pub fn with_timeout(
  tool: Tool(context, call, refusal),
  timeout: Timeout,
) -> Tool(context, call, refusal) {
  Tool(..tool, timeout: Some(timeout))
}

pub fn with_replay(
  tool: Tool(context, call, refusal),
  max_attempts: Int,
) -> Tool(context, call, refusal) {
  Tool(..tool, replay: Some(max_attempts))
}

pub fn replay(tool: Tool(context, call, refusal)) -> Option(Int) {
  tool.replay
}

/// Sets who may call `tool`: the model (`direct`), tool bodies
/// (`from_code`), or both.
pub fn with_callers(
  tool: Tool(context, call, refusal),
  direct: Bool,
  from_code: Bool,
) -> Tool(context, call, refusal) {
  Tool(..tool, direct:, from_code:)
}

pub fn direct(tool: Tool(context, call, refusal)) -> Bool {
  tool.direct
}

/// Whether a tool body may call `tool`: a read that allows it.
pub fn callable_from_code(tool: Tool(context, call, refusal)) -> Bool {
  tool.from_code && tool.recall != None
}

/// Whether `tool` is a read (`fabric/tool.read`).
pub fn is_read(tool: Tool(context, call, refusal)) -> Bool {
  tool.recall != None
}

/// Whether `tool` may be called only from a tool body.
pub fn code_only(tool: Tool(context, call, refusal)) -> Bool {
  !tool.direct && tool.from_code
}

pub fn with_describe(
  tool: Tool(context, call, refusal),
  describe: fn(List(CodeRead)) -> String,
) -> Tool(context, call, refusal) {
  Tool(..tool, describe: Some(describe))
}

pub fn with_reserved(
  tool: Tool(context, call, refusal),
  names: List(String),
) -> Tool(context, call, refusal) {
  Tool(..tool, reserved: names)
}

pub fn reserved(tool: Tool(context, call, refusal)) -> List(String) {
  tool.reserved
}

/// `tool`'s description, given the reads its run's tool bodies may call.
pub fn described(
  tool: Tool(context, call, refusal),
  reads: List(CodeRead),
) -> String {
  case tool.describe {
    Some(describe) -> describe(reads)
    None -> tool.description
  }
}

/// `tool` as a read a tool body may call, if it is one.
pub fn code_read(tool: Tool(context, call, refusal)) -> Result(CodeRead, Nil) {
  case callable_from_code(tool), tool.input_schema, tool.output_schema {
    True, Ok(input), Ok(output) ->
      Ok(CodeRead(tool.name, tool.description, input, output))
    _, _, _ -> Error(Nil)
  }
}

/// Declares `tool`, bound from a definition with `input` as its input
/// codec, a read: two calls with equal read keys (`read_key`) are the same
/// read.
pub fn reads(
  tool: Tool(context, call, refusal),
  input: Codec(input),
) -> Tool(context, call, refusal) {
  Tool(..tool, recall: Some(read_key(input, _)))
}

/// The key of a read asked `arguments`: they are decoded with `input`, the
/// read's input codec, and the value is keyed by `read_key_of`. `Error`
/// when they do not decode. This is the one comparison of two calls of a
/// read: the controller's recall (`recall_key`) and
/// `fabric/tool.read_key` both call it.
pub fn read_key(input: Codec(input), arguments: String) -> Result(String, Nil) {
  codec.decode_json(input, arguments)
  |> result.replace_error(Nil)
  |> result.try(read_key_of(input, _))
}

/// The key of a read asked `item`: `item` encoded with `input`, as text.
/// The encoding is made canonical, every object's keys sorted, so that the
/// key does not depend on the order decoding produced: an object of a
/// `codec.value()` field decodes through a BEAM map, whose key order for
/// more than 32 keys follows its hash and may differ between OTP releases.
/// `Error` when `input` does not encode `item`.
pub fn read_key_of(input: Codec(input), item: input) -> Result(String, Nil) {
  codec.encode(input, item)
  |> result.replace_error(Nil)
  |> result.map(fn(encoded) { value.to_string(canonical(encoded)) })
}

/// `item` with the members of every object sorted by key.
fn canonical(item: value.Value) -> value.Value {
  case item {
    value.Object(members) ->
      members
      |> list.map(fn(member) { #(member.0, canonical(member.1)) })
      |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
      |> value.Object
    value.Array(items) -> value.Array(list.map(items, canonical))
    other -> other
  }
}

/// The arguments of a call of the read `tool` as the run compares them:
/// `Error` for a tool that is not a read or arguments it does not decode.
pub fn recall_key(
  tool: Tool(context, call, refusal),
  arguments: String,
) -> Result(String, Nil) {
  case tool.recall {
    Some(normalise) -> normalise(arguments)
    None -> Error(Nil)
  }
}

pub fn definition_description(definition: Definition(input, output)) -> String {
  definition.description
}

pub fn name(tool: Tool(context, call, refusal)) -> String {
  tool.name
}

pub fn description(tool: Tool(context, call, refusal)) -> String {
  tool.description
}

pub fn input_schema(
  tool: Tool(context, call, refusal),
) -> Result(codec.Schema, codec.SchemaError) {
  tool.input_schema
}

pub fn check(
  tool: Tool(context, call, refusal),
  arguments: String,
) -> Result(Nil, String) {
  tool.check(arguments)
}

pub fn kind(tool: Tool(context, call, refusal)) -> Kind {
  tool.kind
}

pub fn settles_within(tool: Tool(context, call, refusal)) -> Option(Duration) {
  tool.settles_within
}

pub fn timeout(tool: Tool(context, call, refusal)) -> Option(Timeout) {
  tool.timeout
}

pub fn invoke(
  tool: Tool(context, call, refusal),
  context: context,
  call: call,
  arguments: String,
  late: Late(refusal),
) -> Outcome {
  tool.invoke(context, call, arguments, late)
}

/// `tool`, marked as returning media beside its output.
pub fn returning_media(
  tool: Tool(context, call, refusal),
) -> Tool(context, call, refusal) {
  Tool(..tool, media: True)
}

/// Whether `tool`'s handler returns media beside its output.
pub fn returns_media(tool: Tool(context, call, refusal)) -> Bool {
  tool.media
}
