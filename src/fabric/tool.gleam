//// Typed application tools.
////
//// A `Definition` owns a tool's name, description, and input and output
//// codecs. Binding it to a handler produces a `Tool(context)`: the typed
//// input, output, and error disappear behind one invocation, so tools with
//// unrelated types share one list. The declaration the model sees and the
//// decoder that checks its arguments come from the same input codec.
////
//// The handler receives the run's context, the `Call` it answers (its run,
//// its action and the run's correlation), and the decoded business input.
//// A handler that makes requests of its own tags them with
//// `call.correlation` (for example `http_gun.with_correlation`), so its
//// work joins the run's events.
////
//// ## Codecs and processes
////
//// A tool's handler runs in a task of its own. Each call copies that one
//// tool, with its codecs, into the executor and again into the task:
//// never the whole agent, but the tool's codecs twice, so keep a tool's
//// codecs small (made inside their fields). The agent itself is built in
//// each process that runs it from the builder `agent.build` keeps,
//// so make tools inside that builder (a function per tool, called there)
//// rather than once outside it. A tool bound with `bind_settling` also
//// carries what makes the run's setup into its task, which a late
//// settlement needs: the builder.
////
//// Write the input and output codecs by the json_blueprint codec practice
//// (<https://github.com/gleam-dream/json_blueprint/blob/main/docs/CODEC-PRACTICE.md>):
//// make each child codec inside its field, and make a run-time enum (the
//// accounts a desk may name, say) once, before `codec.record`, from small
//// values the agent's builder captures. Check those with
//// `codec.try_string_enum` where they arrive: `codec.string_enum` stops the
//// program at a repeated label.
////
//// A tool bound with `bind_settling` also receives a `Settlement`: a
//// handle with which its result can be settled after the invocation's task
//// was stopped (a cancellation, a host fault in another action, or a task
//// that died), for a tool whose effect outlives its task, such as a
//// workflow that compensates after it is cancelled. The run accepts at most
//// one settlement per action, and only while the action awaits one:
////
//// - **The run is stopping.** Once the executor has confirmed that the
////   action's task no longer runs, the run waits, up to the tool's bound
////   (`settle_within`), for the settlement before it ends, and records it as the
////   action's result, definite or uncertain. A settlement offered before
////   that confirmation waits for it (the task may still be acting); one
////   offered after the bound is refused, and the action stays an uncertain
////   effect.
//// - **The run continues.** An action that became an uncertain effect
////   while the run was not stopping (its task died, or its runner was lost
////   and the run recovered) accepts a definite settlement at any later
////   time, recorded like a reconciliation of exactly that action; the run
////   then continues. An uncertain settlement adds nothing and is refused.
////
//// Whichever is accepted first, a settlement or a reconciliation, is the
//// only one: every later settlement is refused. A refused settlement
//// changes nothing. `settle` then says whether that loses anything:
//// `AlreadyRecorded` when the action has a definite result (its task
//// reported, or it was settled or reconciled), `NotAwaited` when it does
//// not (the bound passed, or the run ended with the action uncertain), and
//// the refusal needs a person; `SettleUnconfirmed` when the store did not
//// confirm either way. A settlement offered while the action's
//// task may still run waits for it to report or be stopped, up to the
//// tool's bound between commits of the run; one the handler offers from
//// its own task is refused at once. The handle reaches the run through the
//// store its invocation ran with.
////
//// ## With saga
////
//// Copy the module `saga_tool` of `consumers/saga_tool` into the
//// application; that consumer compiles and tests it. Saga reports its outcome
//// after task cancellation; Fabric accepts settlement up to
//// `rollback_within`. The workflow and its steps inherit the run's
//// correlation. `saga_tool.tool` binds a definition with `tool.bind_settling`
//// and runs the workflow through `saga/reporting.run_owned`. A definite
//// failure in the report is `tool.Explain` and an unknown one is
//// `tool.Uncertain`; a reporting error whose effect never started is
//// `Explain`, and one whose effect status is unknown is `Uncertain`.
////
//// ## Calling Relay tools
////
//// Copy the module `relay_tools` of `consumers/relay_tools` into the
//// application; that consumer compiles and tests it. `relay_tools.tool` binds
//// a Relay tool definition as a Fabric tool: it calls the peer with the
//// call's correlation and idempotency key and requires the typed output.
//// `relay_tools.failure` maps a failure to `Uncertain` when the request may
//// have been sent and the tool is not marked read-only, and to `Explain`
//// otherwise. See the README and the design layer for composition and failure
//// handling.
////
//// ## Discovering Relay tools
////
//// Copy the module `relay_discovery` of `consumers/relay_tools` into the
//// application; that consumer compiles and tests it.
//// `relay_discovery.discovered` builds a tool from a discovered declaration.
//// It refuses a name the model cannot use (`UnsupportedName`) and a schema
//// outside the supported contract (`UnsupportedSchema`), calls with the
//// discovered declaration, and maps failures with `relay_tools.failure`. See
//// the README and the design layer for composition and failure handling.

import gleam/int
import gleam/list
import json/blueprint/value
import llm_wire/tool as wire_tool

import fabric/internal/invocation.{type Outcome}
import fabric/internal/stored_json
import fabric/internal/tool as core
import fabric/media.{type Media}
import fabric/policy
import fabric/run.{type Timeout}
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/duration.{type Duration}
import json/blueprint/codec.{type Codec}
import sinal/correlation.{type Correlation}

/// A tool's name, description, and input and output codecs. Build one with
/// `define`.
pub type Definition(input, output) =
  core.Definition(input, output)

/// What a typed handler error means.
pub type Failure {
  /// The action definitely failed without its effect. The model sees
  /// `{"error": message}` as the tool's result and the run continues.
  Explain(message: String)
  /// The effect may or may not have happened. The run stops before its next
  /// model turn until the action is reconciled; it is never retried.
  Uncertain(evidence: String)
}

/// The call a handler answers. Read it by label: Fabric may add fields.
///
/// `run` and `action` name this call durably (the action survives restarts,
/// so it can key an idempotent request), and `correlation` is the run's
/// (see `fabric.start`): pass it to the packages the handler calls, such as
/// `http_gun.with_correlation` or Saga's `execution.with_correlation`.
///
/// `action.turn` is the model turn whose reply asked for this call.
///
/// `ancestors` is the run's ancestor chain, parent first and root last:
/// empty for a root run. Each link names an ancestor run and what in it
/// started the run below: `run.AgentParent(run, action)` the delegating
/// action, with the turn it was asked for in `action.turn`;
/// `run.GraphParent` and `run.GraphBranch` the graph activation whose node
/// started it. `source` is the run the family carries on from: the run
/// its root's input named (`input.with_source`), for a root run its own.
///
/// A tool that keeps state beside the transcript starts a run's state from
/// them: `fabric_sandbox` starts a sub-agent's workspace from its parent's
/// tree as the turn before the delegating turn left it, and a
/// continuation's from its source's last tree. The chain is always whole:
/// a run's record keeps it from the run's creation, so a recovered run's
/// calls carry it too. A record may keep none: one written before chains
/// were stored, one an older release rewrote, or a new sub-agent's under a
/// parent that keeps none. Fabric then reads it from the ancestors' records
/// on each call (at most 64 links); when it cannot, the call fails and the
/// body never runs.
///
/// `reads` lets the body call its run's reads (`call_reads`).
pub type Call {
  Call(
    run: run.RunId,
    action: run.ActionId,
    correlation: Correlation,
    ancestors: List(run.Parent),
    source: Option(run.RunId),
    reads: Reads,
  )
}

/// Who may call a tool (`callable_from`): the model (`Direct`), code a tool
/// body runs (`Code`), such as the Lua of `fabric_sandbox`, or both.
pub type Callers {
  Direct
  Code
  Both
}

/// A read a tool body may call: its name, description, and the schemas of
/// its input and output. Read it by label.
pub type CodeRead =
  core.CodeRead

/// What a tool body may call through its `Call` (`call_reads`).
pub opaque type Reads {
  Reads(
    names: List(CodeRead),
    call: fn(List(#(String, String))) -> List(Result(String, ReadError)),
  )
}

/// Why a read called from a tool body has no result.
pub type ReadError {
  /// The run has no read named `name` that code may call.
  NotCallable(name: String)
  /// The arguments do not decode with the read's input codec.
  InvalidArguments(detail: String)
  /// The policy denied the call, required an approval (which code cannot
  /// ask for), or handed it over; or the calling body is itself a read's,
  /// which may call no read.
  Refused(reason: String)
  /// The read's own failure: its result content, as the model would see
  /// it, `{"error": ...}`.
  ReadFailed(content: String)
  /// The call got no result: the run is stopping, the store cannot record
  /// a call from code (a record version before 11), the body that calls
  /// is not this run's running action, or the read's attempts ran out.
  Unavailable(reason: String)
}

/// A tool bound to its handler, for an agent's tool list. Build one with
/// `bind` or `bind_settling`.
pub type Tool(context) =
  core.Tool(context, Call, SettleError)

/// A handle on one invocation of a tool bound with `bind_settling`, to
/// settle its result after its task was stopped. Whoever holds it may
/// settle; the first settlement the run accepts is the only one.
pub opaque type Settlement(output) {
  Settlement(
    output: Codec(output),
    deliver: core.Late(SettleError),
    action: run.ActionRef,
  )
}

/// Why a settlement was not recorded. Nothing changed in either case.
pub type SettleError {
  /// The action already has a definite result: its task reported, or it
  /// was settled or reconciled. Nothing the settlement knows is lost.
  AlreadyRecorded
  /// The action does not await a settlement and has no definite result:
  /// its task did not stop within the tool's bound, the bound passed, the
  /// run ended with the action uncertain, or an uncertain settlement was
  /// offered for an action that is already uncertain. What the settlement
  /// knows reaches the run only through a person (`fabric.reconcile`); the
  /// refusal is observed as `settlement_refused` (`fabric/telemetry`).
  NotAwaited
  /// The run could not be read or written, or its runner did not take the
  /// settlement: whether it was recorded is not confirmed. A write the
  /// store reported unavailable has an unknown outcome.
  SettleUnconfirmed(reason: String)
}

pub fn define(
  name: String,
  description: String,
  input: Codec(input),
  output: Codec(output),
) -> Definition(input, output) {
  core.define(name, description, input, output)
}

/// The name the model calls the tool by.
pub fn name(definition: Definition(input, output)) -> String {
  core.definition_name(definition)
}

/// The description the model reads.
pub fn description(definition: Definition(input, output)) -> String {
  core.definition_description(definition)
}

/// The codec of the tool's arguments: its JSON Schema is what the model is
/// told, and it decodes what the model sends. Another runtime that serves
/// the same tool (an MCP server, say) can declare and decode with it.
pub fn input_codec(definition: Definition(input, output)) -> Codec(input) {
  core.definition_input(definition)
}

/// The codec of the tool's result, as the model reads it.
pub fn output_codec(definition: Definition(input, output)) -> Codec(output) {
  core.definition_output(definition)
}

/// Binds a typed handler. `classify` decides, for every typed error, what
/// it means: a definite failure the model sees (`Explain`), or an effect that
/// may have happened (`Uncertain`), which blocks the run until it is
/// reconciled. There is no default: a timeout after a request was sent must
/// not look like a clean failure the model could simply retry.
///
/// The handler runs in its own task with the run's context, the `Call` it
/// answers and the decoded input. Its body is bounded by the agent's
/// timeout (`agent.with_tool_timeout`, 60 s by default) or `with_timeout`.
pub fn bind(
  definition: Definition(input, output),
  handler: fn(context, Call, input) -> Result(output, error),
  classify: fn(error) -> Failure,
) -> Tool(context) {
  let input = core.definition_input(definition)
  let output = core.definition_output(definition)
  core.handler(
    definition,
    fn(context, call, arguments, _late) {
      case codec.decode_json(input, arguments) {
        Error(error) ->
          invocation.ArgumentsRejected(codec.describe_decode_error(error))
        Ok(value) ->
          case handler(context, call, value) {
            Ok(value) -> core.encode(output, value)
            Error(error) -> failure(classify(error))
          }
      }
    },
    None,
  )
}

/// Binds a typed handler that returns media beside its typed output, such
/// as a screenshot or a rendered PDF (`fabric/media`). The output is
/// encoded and shown as for `bind`; the media reach the model after it,
/// inside the same tool result, never as text (ADR 0048):
///
/// ```gleam
/// tool.bind_with_media(click_definition(), fn(screen, _call, input) {
///   use Nil <- result.try(screen.click(input.x, input.y))
///   // The click happened: a screenshot that fails is reported, not an
///   // error, so the model does not click again.
///   case screen.settled_png() {
///     Ok(png) -> Ok(#(Clicked(input.x, input.y, None), [media.png(png)]))
///     Error(reason) -> Ok(#(Clicked(input.x, input.y, Some(reason)), []))
///   }
/// }, classify)
/// ```
///
/// An empty list is a plain result. The action and the transcript keep the
/// media, so a recovered or follow-on run sends them again; this needs
/// record version 13, and a run of an agent with such a tool is refused
/// under an earlier writer (`fabric.MediaUnsupported`). Their base64 bytes
/// count toward the agent's result bound (`agent.with_max_result_bytes`,
/// 1 MiB by default), and every request carries every media item still in
/// the conversation: shrink screenshots before returning them, raise the
/// model's request bound (`llm_wire.with_limit(limit.RequestBytes, ..)` on
/// the configuration given to `fabric/llm`), and let a view elide old
/// results (`agent.with_view`), which drops their media. A provider that
/// does not take a media type in a tool result refuses the next request,
/// and the run ends with that model failure.
///
/// A read (`read`), a settling tool (`bind_settling`) and a reconciliation
/// carry no media: a read's recalled result would replay stale media.
pub fn bind_with_media(
  definition: Definition(input, output),
  handler: fn(context, Call, input) -> Result(#(output, List(Media)), error),
  classify: fn(error) -> Failure,
) -> Tool(context) {
  let input = core.definition_input(definition)
  let output = core.definition_output(definition)
  core.handler(
    definition,
    fn(context, call, arguments, _late) {
      case codec.decode_json(input, arguments) {
        Error(error) ->
          invocation.ArgumentsRejected(codec.describe_decode_error(error))
        Ok(value) ->
          case handler(context, call, value) {
            Ok(#(value, media)) -> core.encode_with_media(output, value, media)
            Error(error) -> failure(classify(error))
          }
      }
    },
    None,
  )
  |> core.returning_media
}

/// How many times in all a read's body may start (`read`) unless
/// `with_replay` sets another bound.
pub const read_attempts = 3

/// Binds a handler that only reads: it changes nothing outside the run, so
/// one run reads one world. Within a run, a call whose arguments equal
/// those of an earlier call of this tool that succeeded is answered with
/// that call's recorded result, and the body does not run. Arguments are
/// equal when they decode with the definition's input codec to values that
/// encode to the same JSON, with every object's keys sorted, so the order
/// of their keys and their spacing do not matter; `read_key` gives the text
/// compared. This relies on the input
/// codec: its encoding must keep every field that changes what the read
/// returns (an encoding that drops or redacts one makes two different
/// questions equal, and the second gets the first's answer), and must be the
/// same on every node that runs the agent. Identical calls of one model
/// turn share one run of the body, and each gets its result.
/// `run.ActionRecord.recalled_from` names the action whose body produced a
/// result that was not its own.
///
/// The policy still decides every call, and an approval it requires is
/// still asked for: only the body is skipped. A read that failed is not
/// remembered, so the next identical call runs the body; nor is any result
/// of another run, a sub-agent's included. The run record is what is
/// remembered, so a recovered run answers a repeated read as the run it
/// continues would have.
///
/// A reconciliation (`fabric.reconcile`) of a read that ran out of attempts
/// is a person's account, not a read result: it is not recalled, and the
/// next identical call runs the body. Its content was placed in the
/// transcript all the same, so an application that derives what the model
/// received from the record treats a `Reconciled` read as received.
///
/// `Error(message)` is a definite failure the model sees (`Explain`): the
/// body changes nothing, so it reports no uncertain effect. A body that
/// crashed, ran past its timeout or lost its runner has no result and starts
/// again, up to `read_attempts` starts in all (`with_replay` sets another
/// bound). A read still without a result after those starts, or one queued
/// with an executor that died, is uncertain like any tool, and an identical
/// read then runs itself with its own starts. A tool
/// whose calls change something, or that must see the source again on each
/// call (polling a job's status, say), is bound with `bind`.
pub fn read(
  definition: Definition(input, output),
  handler: fn(context, Call, input) -> Result(output, String),
) -> Tool(context) {
  bind(definition, handler, Explain)
  |> core.reads(core.definition_input(definition))
  |> core.with_replay(read_attempts)
}

/// The text by which Fabric compares two calls of a read of `definition`
/// (`read`), for the arguments a call carries: `arguments_json` decoded
/// with the definition's input codec and encoded again, every object's keys
/// sorted at every level. A run decides its recalls with this same
/// function, applied to its stored calls, so for two calls of one tool
/// bound with `read`:
///
/// - equal keys are calls Fabric treats as one read: the later one is
///   answered from the earlier one's success, and identical calls of one
///   model turn share one body;
/// - different keys are calls Fabric runs apart.
///
/// `Error(Nil)` when the input codec does not decode the arguments: such a
/// call has no key. Fabric refuses it before the policy, so it is never a
/// read. The arguments are read under json_blueprint's default limits, as a
/// call's arguments are when a reply is admitted.
///
/// The key names the question, to compare and to store, and is itself JSON
/// that the input codec decodes to the same question. It is only as good
/// as the input codec, as `read` describes, and it is computed with the
/// codec given here: a key made with another version of the codec names
/// the question as that version read it.
///
/// ```gleam
/// tool.read_key(balance_definition(), "{ \"day\": 3, \"account\": \"acme\" }")
/// // Ok("{\"account\":\"acme\",\"day\":3}")
/// ```
pub fn read_key(
  definition: Definition(input, output),
  arguments_json: String,
) -> Result(String, Nil) {
  core.read_key(core.definition_input(definition), arguments_json)
}

/// `read_key` for a typed input: the key of every call whose arguments
/// decode to `input`, without writing the JSON first. `read_key` is this
/// function applied to the decoded arguments, so the two agree for an input
/// codec that decodes what it encodes.
///
/// `Error(Nil)` when the input codec does not encode `input`.
///
/// ```gleam
/// tool.read_key_of(balance_definition(), Query(account: "acme", day: 3))
/// // Ok("{\"account\":\"acme\",\"day\":3}")
/// ```
pub fn read_key_of(
  definition: Definition(input, output),
  input: input,
) -> Result(String, Nil) {
  core.read_key_of(core.definition_input(definition), input)
}

/// Binds a typed handler that also receives its invocation's `Settlement` (see
/// the module documentation), and whose stopped run waits up to `settle_within`
/// for that settlement before recording an uncertain effect. `settle_within` must
/// be at least 1 ms and at most 2^32 - 1 ms, the longest timer the runtime
/// sets (`agent.build` checks it). The handler's own result is used when it
/// returns; the settlement matters only once its task was stopped, also by
/// its body timeout. `classify` is as for `bind`.
pub fn bind_settling(
  definition: Definition(input, output),
  handler: fn(context, Call, input, Settlement(output)) -> Result(output, error),
  classify: fn(error) -> Failure,
  settle_within within: Duration,
) -> Tool(context) {
  let input = core.definition_input(definition)
  let output = core.definition_output(definition)
  core.handler(
    definition,
    fn(context, call, arguments, late) {
      case codec.decode_json(input, arguments) {
        Error(error) ->
          invocation.ArgumentsRejected(codec.describe_decode_error(error))
        Ok(value) -> {
          let call: Call = call
          let settlement =
            Settlement(output, late, run.ActionRef(call.run, call.action))
          case handler(context, call, value, settlement) {
            Ok(value) -> core.encode(output, value)
            Error(error) -> failure(classify(error))
          }
        }
      }
    },
    Some(within),
  )
}

/// Settles the invocation's result: an output, encoded with the tool's
/// output codec, or a typed failure, `Explain` (definite) or `Uncertain`.
/// Blocks until the run has recorded or refused it. A refusal is observed
/// (`settlement_refused`) with `summary`: what a person needs to reconcile
/// the action when the run did not record the settlement. The summary goes
/// to telemetry handlers, so it must not carry secrets.
pub fn settle(
  settlement: Settlement(output),
  result: Result(output, Failure),
  summary summary: String,
) -> Result(Nil, SettleError) {
  settlement.deliver(
    case result {
      Ok(value) -> core.encode(settlement.output, value)
      Error(error) -> failure(error)
    },
    summary,
  )
}

/// The action this settlement settles: its run and its action id, the
/// reference `fabric.reconcile` takes when the settlement is refused and a
/// person reconciles instead.
pub fn action(settlement: Settlement(output)) -> run.ActionRef {
  settlement.action
}

/// The content `fabric.reconcile` and `fabric.reconcile_stored` take for an
/// action of `definition`: the output encoded with the tool's output codec,
/// as the handler's result would have been, or for `Error(message)` the
/// definite failure the model sees (`{"error": message}`, as for
/// `Explain`). Use it instead of writing the JSON by hand; `reconciled`
/// reads the recorded content back.
///
/// ```gleam
/// let assert Ok(content) =
///   tool.reconciliation(refund_definition, Ok(Refund(id: "r-1")))
/// fabric.reconcile(handle, uncertain.reference, content)
/// ```
pub fn reconciliation(
  definition: Definition(input, output),
  result: Result(output, String),
) -> Result(String, codec.EncodeError) {
  case result {
    Ok(value) -> codec.encode_json(core.definition_output(definition), value)
    Error(message) -> Ok(invocation.error_content(message))
  }
}

/// The content `fabric.reconcile` takes when a person cannot yet say what
/// happened: `{"unconfirmed": note}`, which tells the model the effect may
/// or may not have happened and why, so it does not report the effect as
/// done or as failed.
///
/// An uncertain effect waits for a reconciliation, and the run with it. Leave
/// it unreconciled while the answer is near: the run stays `Suspended`, and
/// `fabric.reconcile` with `reconciliation` later records what happened.
/// Reconcile it as unconfirmed only to let the run go on without the
/// answer: the action then ends `Reconciled` and leaves the run's uncertain
/// effects, so the application tracks the open question from there, and a
/// policy that must not repeat the effect refuses a second call itself.
///
/// ```gleam
/// let content =
///   tool.unconfirmed_reconciliation("finance is checking with the provider")
/// fabric.reconcile(handle, uncertain.reference, content)
/// ```
pub fn unconfirmed_reconciliation(note: String) -> String {
  invocation.unconfirmed_content(note)
}

/// What the content of a reconciled action says, as `reconciled` reads it.
pub type Reconciliation(output) {
  /// An output of the tool: content the definition's output codec decodes,
  /// as `reconciliation(definition, Ok(output))` writes it.
  Answered(output: output)
  /// The definite failure `reconciliation(definition, Error(message))`
  /// writes: the action did not have its effect, and there is no output.
  Failed(message: String)
  /// The note `unconfirmed_reconciliation(note)` writes: nobody knows yet
  /// whether the effect happened, and there is no output.
  Unconfirmed(note: String)
  /// Neither form, and not an output the definition decodes: text a person
  /// passed to `fabric.reconcile` without `reconciliation`, or an output
  /// recorded under another version of the output codec. The content is
  /// returned as recorded; Fabric does not guess what it meant.
  Unreadable(content: String)
}

/// Reads the content of a reconciled action of `definition`
/// (`run.Reconciled(content)`): an output, a failure, an unconfirmed note,
/// or none of them. The model received that content as the call's result
/// whichever it is.
///
/// The failure and the note are read by the code that writes them
/// (`reconciliation`, `unconfirmed_reconciliation`), so what those two
/// write, this reads back: `Error(message)` as `Failed(message)` and a note
/// as `Unconfirmed(note)`, whatever their size (a reconciliation is not
/// bounded by `max_result_bytes`, and no parse limit is applied here). The
/// two forms are recognised by shape, a JSON object whose one member is
/// `error` or `unconfirmed` and holds text, so the same object written by
/// hand, spaced otherwise, reads the same. The stored form is that of
/// Fabric 0.8.0 and earlier, so content those releases recorded is read
/// too.
///
/// Content of neither form is decoded with the definition's output codec:
/// `Answered(output)` when it decodes, `Unreadable(content)` when it does
/// not.
///
/// One case is ambiguous in the stored form. A tool whose own output
/// encodes as one of the two forms, `{"error": "…"}` or
/// `{"unconfirmed": "…"}`, stores a reconciled output and a reconciled
/// failure (or note) as the same text, and the model reads the same text
/// either way: `reconciled` then says `Failed` (or `Unconfirmed`), never
/// `Answered`. Give such a tool an output of another shape (a second
/// member, or another member name) if its reconciliations must be told
/// apart. An action a late settlement resolved (`settle`) is recorded as a
/// reconciliation and reads the same way: its output as `Answered`, an
/// `Explain` as `Failed`.
///
/// ```gleam
/// case action.state {
///   run.Reconciled(content) ->
///     case tool.reconciled(refund_definition, content) {
///       tool.Answered(refund) -> record(refund)
///       tool.Failed(message) -> record_failure(message)
///       tool.Unconfirmed(note) -> keep_open(note)
///       tool.Unreadable(content) -> ask_a_person(content)
///     }
///   _ -> Nil
/// }
/// ```
pub fn reconciled(
  definition: Definition(input, output),
  content: String,
) -> Reconciliation(output) {
  case invocation.no_answer(content) {
    Ok(invocation.Failure(message)) -> Failed(message)
    Ok(invocation.Unconfirmed(note)) -> Unconfirmed(note)
    Error(Nil) ->
      case stored_json.decode(core.definition_output(definition), content) {
        Ok(output) -> Answered(output)
        Error(_) -> Unreadable(content)
      }
  }
}

/// Lets the runtime start this tool's body again, up to `max_attempts`
/// starts in all, when an attempt ends without a result of its own: its
/// body crashed, ran past its timeout, or its runner was lost (a restart,
/// a lost node). Without it, such an action becomes an uncertain effect
/// that a person reconciles.
///
/// Use it only for a tool whose effect is safe to repeat: a write the
/// handler makes idempotent (keyed by `call.run` and `call.action`, which
/// stay the same across attempts). Declare a read with `read`, which
/// replays already; `with_replay` on a read changes its bound. A typed failure the
/// handler returns (`Explain`, `Uncertain`) is never replayed, nor is a
/// tool stopped by a cancellation. An approved action that is replayed,
/// after a crash, a timeout or a lost runner, asks for its approval again,
/// as any approved action does at recovery: its body may start only in the
/// step that approved it, which carries the answer's context. `agent.build` refuses fewer than 1 or more than 100
/// attempts (`InvalidToolLimit`); `run.ActionRecord.replays` counts the
/// replays.
pub fn with_replay(tool: Tool(context), max_attempts: Int) -> Tool(context) {
  core.with_replay(tool, max_attempts)
}

fn failure(failure: Failure) -> Outcome {
  case failure {
    Explain(message) ->
      invocation.FailedVisibly(invocation.error_content(message))
    Uncertain(evidence) -> invocation.EffectUncertain(evidence)
  }
}

/// The typed input of `action` when it calls `definition`: the policy's
/// typed match on a tool. `Ok(None)` when the action calls another tool.
/// A graph node whose operation has the tool's name (built from the same
/// definition, say) matches too.
///
/// `Error(detail)` when the action names this definition's tool but its
/// arguments do not decode with this definition's input codec: the
/// definition the policy matches on is not the one the agent's tool was
/// bound from (another definition shares its name). The runtime decoded
/// the arguments with the bound tool's codec before the policy ran, so
/// this happens only when the two drifted apart. Pass it on as the
/// policy's error, which stops the run: an action the policy cannot read
/// is never allowed by a fall-through.
///
/// ```gleam
/// fn policy(member: Member, action: policy.Action) {
///   use reservation <- result.try(tool.input(reserve_definition(), action))
///   case reservation {
///     Some(Reservation(isbn:)) -> check_reservation(member, isbn)
///     None -> Ok(policy.Allow)
///   }
/// }
/// ```
pub fn input(
  definition: Definition(input, output),
  action: policy.Action,
) -> Result(Option(input), String) {
  let name = core.definition_name(definition)
  case action.name == name {
    False -> Ok(None)
    True ->
      codec.decode_json(
        core.definition_input(definition),
        action.arguments_json,
      )
      |> result.map(Some)
      |> result.map_error(fn(error) {
        "the arguments of "
        <> name
        <> " do not decode with the policy's definition: "
        <> codec.describe_decode_error(error)
      })
  }
}

/// Bounds this tool's body by `timeout` instead of the agent's
/// (`agent.with_tool_timeout`): `run.After(duration)`, or `run.Infinity` for
/// a body that may run as long as it needs. A body still running at its
/// timeout is stopped and its action becomes an uncertain effect (it may
/// have acted), unless the tool is replayable (`with_replay`).
/// `agent.build` refuses a timeout under 1 ms or over 2^32 - 1 ms
/// (`InvalidToolLimit`). A sub-agent delegation has no body: its child
/// run's own limits bound it.
pub fn with_timeout(tool: Tool(context), timeout: Timeout) -> Tool(context) {
  core.with_timeout(tool, timeout)
}

/// Sets who may call `tool`: the model (`Direct`), code a tool body runs
/// (`Code`), or `Both`, the default. A tool that is not `Direct` is not
/// declared to the model, and the model's call of it is refused as unknown.
/// Only a read (`read`) is callable from code: one set to `Code` that is not
/// a read is refused by `agent.build` (`agent.CodeOnlyToolNotRead`), and
/// `Both` on a tool that is not a read means `Direct`.
pub fn callable_from(tool: Tool(context), callers: Callers) -> Tool(context) {
  case callers {
    Direct -> core.with_callers(tool, True, False)
    Code -> core.with_callers(tool, False, True)
    Both -> core.with_callers(tool, True, True)
  }
}

/// Renders `tool`'s description, as the model reads it, from the reads its
/// run's tool bodies may call, in tool order: a tool that runs code (the
/// `lua` tool of `fabric_sandbox`) tells the model what that code may call.
pub fn describing_reads(
  tool: Tool(context),
  describe: fn(List(CodeRead)) -> String,
) -> Tool(context) {
  core.with_describe(tool, describe)
}

/// Keeps `names` for the code `tool` runs, beside the reads it may call:
/// `agent.build` refuses a read callable from code with one of them
/// (`agent.ReservedReadName`). The `lua` tool of `fabric_sandbox` keeps
/// `all` and `null` (`tools.all`, `tools.null`).
pub fn reserving_read_names(
  tool: Tool(context),
  names: List(String),
) -> Tool(context) {
  core.with_reserved(tool, names)
}

/// Calls reads of the run `call` belongs to, from the body answering
/// `call`, and waits for every result, in order. Each item is a read's name
/// and its arguments as JSON; a success is the read's output as JSON.
///
/// Each call is an action of the run, nested under the calling one
/// (`run.ActionRecord.caller`), and is decided as a model's call is: the
/// policy sees it, a refusal is `Refused` (an approval cannot be asked for
/// from code), an earlier identical read that succeeded answers it without
/// its body (`read`), and the calls run at once within the agent's
/// concurrency (`agent.with_max_concurrency`), the calling body's slot
/// lent to them while it waits. A result is bounded as any tool result
/// (`agent.with_max_result_bytes`). A body whose run crashes runs again if
/// its tool is replayable (`with_replay`): its repeated reads are answered
/// from the record, and a read its lost runner left without a result is
/// withdrawn and runs again.
///
/// The tool's timeout (`with_timeout`, `agent.with_tool_timeout`) counts
/// from the body's start to its result, time spent waiting on these reads
/// included. A bound the body keeps on its own work, such as the Lua time
/// limit of `fabric_sandbox`, may leave that wait out.
///
/// The body of a read may call no read: each of its calls is `Refused`,
/// since a call of the read itself would wait for the body that waits for
/// it.
///
/// No bound limits how many reads one body calls. Each is an action of
/// the run, stored with its record, and every later commit of the run
/// encodes the record again with them, so a body that calls many reads
/// makes every later step of its run slower and its record larger.
pub fn call_reads(
  call: Call,
  calls: List(#(String, String)),
) -> List(Result(String, ReadError)) {
  case calls {
    [] -> []
    _ -> call.reads.call(calls)
  }
}

/// `call_reads` with one read.
pub fn call_read(
  call: Call,
  name: String,
  arguments_json: String,
) -> Result(String, ReadError) {
  case call_reads(call, [#(name, arguments_json)]) {
    [result] -> result
    _ -> Error(Unavailable("the run answered no result"))
  }
}

/// The reads a tool body answering `call` may call.
pub fn callable_reads(call: Call) -> List(CodeRead) {
  call.reads.names
}

/// No reads: a `Call` made outside a run, such as in a test of a handler.
/// Every call of a read is `NotCallable`.
pub fn no_reads() -> Reads {
  Reads([], fn(calls) {
    list.map(calls, fn(call) { Error(NotCallable(call.0)) })
  })
}

/// The reads a run's runner offers a body. Internal to Fabric.
@internal
pub fn reads(
  names: List(CodeRead),
  call: fn(List(#(String, String))) -> List(Result(String, ReadError)),
) -> Reads {
  Reads(names, call)
}

/// Whether a tool name fits the model providers' shared grammar:
/// 1–64 ASCII letters, digits, underscores or hyphens.
pub fn valid_name(name: String) -> Bool {
  wire_tool.check_name(name) |> result.is_ok
}

/// An external idempotency key for this logical action. Stable across
/// replay, independent of correlation, with unambiguous part boundaries.
pub fn idempotency_key(call: Call) -> String {
  run.id_from_parts("action", [
    value.to_string(
      value.Array([
        value.String(run.id_to_string(call.run)),
        value.String(int.to_string(call.action.turn)),
        value.String(call.action.call_id),
      ]),
    ),
  ])
  |> run.id_to_string
}
