//// The alternative to a fresh follow-on run after a handover, for a short
//// wait: continue the handed-over conversation from the decision
//// (`fabric.handover_history`, `input.continuation`). The continued input
//// carries every read the handed-over run made, however old, and takes
//// nothing beside the history. `usage/handover` calls it.

import fabric
import fabric/agent
import fabric/input
import fabric/run
import fabric/store
import gleam/option.{None}
import gleam/result
import gleam/string

// snips-start: handover-continuation
/// For a short wait: a follow-on run that continues the handed-over
/// conversation from the decision, given as the call's result. It carries
/// every read the handed-over run made, however old. The caller retains
/// `id` first; a retry after an unconfirmed start reuses it.
pub fn continue_handed_over(
  runs: store.Store,
  desk: agent.Agent(context, answer),
  id id: run.RunId,
  handed handed: run.RunId,
  deciding deciding: context,
  following following: context,
  decided decided: String,
) -> Result(fabric.Run(context, answer), String) {
  use first <- result.try(
    fabric.open(runs, desk, deciding, handed)
    |> result.map_error(string.inspect),
  )
  use snapshot <- result.try(
    fabric.snapshot(first) |> result.map_error(string.inspect),
  )
  use history <- result.try(
    fabric.handover_history(snapshot, result: decided)
    |> result.map_error(string.inspect),
  )
  use follow <- result.try(
    input.continuation(history) |> result.map_error(string.inspect),
  )
  fabric.start_with_input(
    runs,
    desk,
    id:,
    context: following,
    input: follow,
    correlation: None,
  )
  |> result.map_error(string.inspect)
}
// snips-end: handover-continuation
