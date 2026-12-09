// snips-start: setup
import fabric/agent.{type Agent, type ConfigError}
import fabric/model.{type Model}
import fabric/policy
import fabric_sandbox.{type Sandbox}
import fabric_sandbox/persistence
import gleam/erlang/process
import gleam/otp/static_supervisor

pub fn start() -> Sandbox {
  let trees = process.new_name("trees")
  let sandbox =
    fabric_sandbox.new(process.new_name("sandbox"))
    |> fabric_sandbox.with_persistence(persistence.in_memory(trees))

  // The trees first, the sandbox after them: the sandbox saves into them.
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.RestForOne)
    |> static_supervisor.add(persistence.in_memory_supervised(trees))
    |> static_supervisor.add(fabric_sandbox.supervised(sandbox))
    |> static_supervisor.start
  sandbox
}

/// An agent whose one tool is `lua`. The builder captures the sandbox,
/// which is a name and settings, not a process.
pub fn analyst(
  sandbox: Sandbox,
  model: Model,
) -> Result(Agent(Nil, String), List(ConfigError)) {
  agent.build(fn() {
    agent.new(
      "analyst",
      model,
      [fabric_sandbox.tool(sandbox)],
      policy.always_allow(),
    )
  })
}
// snips-end: setup
