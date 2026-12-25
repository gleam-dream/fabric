//// Codecs in tools, made where Fabric builds the agent. The agent's builder
//// captures the desk's account ids and the model, nothing built; each
//// process that runs the agent makes the tool and its codecs.

// snips-start: codecs
import fabric/agent.{type Agent}
import fabric/model.{type Model}
import fabric/policy
import fabric/tool
import gleam/list
import gleam/result
import json/blueprint/codec.{type Codec}

pub type Line {
  Line(memo: String, cents: Int)
}

pub type Transfer {
  Transfer(to: String, lines: List(Line))
}

/// The payee is a run-time enum of the desk's account ids. It is made before
/// the record, whose block runs again on each use of the codec.
fn transfer_codec(accounts: List(String)) -> Codec(Transfer) {
  let payee = codec.string_enum(payees(accounts))
  use <- codec.record
  use to <- codec.field("to", payee, get: fn(transfer: Transfer) { transfer.to })
  use lines <- codec.field(
    "lines",
    codec.list(of: line_codec()),
    get: fn(transfer: Transfer) { transfer.lines },
  )
  codec.build(fn(row) { Transfer(to: to(row), lines: lines(row)) })
}

fn payees(accounts: List(String)) -> List(#(String, String)) {
  list.map(accounts, fn(id) { #(id, id) })
}

fn line_codec() -> Codec(Line) {
  use <- codec.record
  use memo <- codec.field("memo", codec.string(), get: fn(line: Line) {
    line.memo
  })
  use cents <- codec.field("cents", codec.int(), get: fn(line: Line) {
    line.cents
  })
  codec.build(fn(row) { Line(memo: memo(row), cents: cents(row)) })
}

fn transfer_tool(accounts: List(String)) -> tool.Tool(Nil) {
  tool.define(
    "transfer",
    "Pay one of the desk's accounts.",
    transfer_codec(accounts),
    codec.string(),
  )
  |> tool.bind(
    fn(_context, _call, transfer: Transfer) -> Result(String, Nil) {
      Ok("paid " <> transfer.to)
    },
    fn(_) { tool.Explain("transfer failed") },
  )
}

/// The desk's agent, which may pay `accounts`: ids the application loads
/// once and gives every run, so that the agent `open`, `recover` and the
/// sweeper build is the one each run started with. The builder captures
/// the ids and the model; `transfer_tool` runs in every process that builds
/// it. Run-time labels can repeat, which stops the program where the enum
/// is made, so they are checked where they arrive.
pub fn payer(
  model: Model,
  accounts: List(String),
) -> Result(Agent(Nil, String), String) {
  use _ <- result.try(
    codec.try_string_enum(payees(accounts))
    |> result.map_error(codec.describe_definition_error),
  )
  agent.build(fn() {
    agent.new("payer", model, [transfer_tool(accounts)], policy.always_allow())
  })
  |> result.map_error(agent.describe_config_errors)
}
// snips-end: codecs
