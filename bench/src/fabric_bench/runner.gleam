//// Runs one task in one arm with one model and measures the run.

import fabric
import fabric/agent
import fabric/model.{AssistantMessage}
import fabric/policy
import fabric/run
import fabric/store
import fabric/tool
import fabric/view
import fabric_bench/arm.{type Arm}
import fabric_bench/price
import fabric_bench/refunds/desk
import fabric_bench/refunds/grade
import fabric_bench/task.{type Task}
import fabric_sandbox
import fabric_sandbox/persistence
import fabric_sandbox/workspace
import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/time/duration
import gleam/time/timestamp

/// How a run is made.
pub type Settings {
  Settings(
    /// The model's window, in tokens.
    window: Int,
    /// Which repetition this is; it is part of the run id.
    round: Int,
    /// The model's name as results report it.
    model_name: String,
    /// The least time between two model calls, in milliseconds.
    gap_ms: Int,
  )
}

/// One run's measurements: a row of the results file.
pub type Row {
  Row(
    task: String,
    arm: String,
    model: String,
    round: Int,
    window: Int,
    /// Whether the run completed with an answer the task's check accepts,
    /// or, for a task graded on its writes, whether its writes succeed
    /// (`grade.Score.success`) however the run ended.
    success: Bool,
    /// `completed`, or how the run ended otherwise.
    outcome: String,
    /// Model attempts.
    turns: Int,
    /// Every input token, cached ones included.
    input_tokens: Int,
    /// The part of the input read from the provider's cache, and the part
    /// written to it; 0 where the provider reported none.
    cache_read_tokens: Int,
    cache_write_tokens: Int,
    output_tokens: Int,
    /// Replies whose provider reported no usage: the token counts miss
    /// theirs.
    unreported_replies: Int,
    /// What the run's tokens cost in US dollars at the price table
    /// (`fabric_bench/price`), or `None` for a model without an entry and
    /// for a run with an unreported reply, whose cost is unknown.
    cost: Option(Float),
    /// The largest request the model received, in estimated tokens.
    max_view: Int,
    /// The size of the whole recorded transcript, in estimated tokens.
    transcript: Int,
    /// Calls to the view tools.
    view_calls: Int,
    /// Time spent in model calls, without the pacing gap.
    model_ms: Int,
    wall_ms: Int,
    answer: String,
    /// The grade of the run's write log, for a task graded on its writes.
    writes: Option(grade.Score),
  )
}

/// Runs `task` in `arm` with `inner` as the model.
pub fn run(
  task: Task,
  arm: Arm,
  inner: model.Model,
  settings: Settings,
) -> Row {
  let sizes = process.new_subject()
  let observe = fn(size) { process.send(sizes, size) }
  let id = arm.run_id(task.name, arm, settings.round)
  let model =
    inner
    |> arm.paced(settings.gap_ms, process.sleep)
    |> arm.wrap(arm, settings.window, observe)
  let reads = list.map(task.tools, tool.callable_from(_, arm.callers(arm)))
  let #(reads, release) = case task.workspace, arm.callers(arm) {
    task.NoFiles, tool.Direct -> #(reads, fn() { Nil })
    task.Readable(files), tool.Direct -> #(
      list.append(task.file_reads(files), reads),
      fn() { Nil },
    )
    workspace, _ -> {
      let #(lua, release) = sandbox_tool(id, task.files(workspace))
      #([lua, ..reads], release)
    }
  }
  let #(tools, policy, ledger) = case task.goal {
    task.Answer(_) -> #(reads, policy.always_allow(), None)
    task.Writes(_) -> {
      let ledger = desk.start()
      #(list.append(reads, desk.tools(ledger)), desk.policy(), Some(ledger))
    }
  }
  let assert Ok(the_agent) =
    agent.build(fn() {
      let spec =
        agent.new(
          "bench-" <> task.name <> "-" <> arm.name(arm),
          model,
          tools,
          policy,
        )
        |> agent.with_approvers(desk.approvers())
        |> agent.with_system_prompt(arm.system_prompt(arm, settings.window))
        |> agent.with_max_turns(80)
        |> agent.with_tool_timeout(run.After(duration.seconds(30)))
        |> agent.with_model_timeout(run.After(duration.seconds(320)))
      case arm.viewed(arm) {
        True ->
          spec
          |> agent.with_view(settings.window)
          |> agent.with_status_line(fn(meter: view.Meter) {
            observe(meter.view_tokens)
            arm.status_line(meter)
          })
        False -> spec
      }
    })
  let runs = store.in_memory(process.new_name("bench_runs"))
  let assert Ok(Nil) = store.start(runs)
  let started = timestamp.system_time()
  let assert Ok(handle) =
    fabric.start(
      runs,
      the_agent,
      id:,
      context: Nil,
      prompt: task.prompt,
      correlation: None,
    )
  let status = case task.goal, ledger {
    task.Writes(key), Some(ledger) ->
      desk.drive(
        handle,
        key,
        ledger,
        timestamp.add(started, duration.minutes(25)),
      )
    _, _ -> fabric.await(handle, within: duration.minutes(25))
  }
  let wall = timestamp.difference(started, timestamp.system_time())
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert Ok(Nil) = store.stop(runs)
  release()
  let writes = case task.goal, ledger {
    task.Writes(key), Some(ledger) -> {
      let log = desk.log(ledger)
      desk.stop(ledger)
      let assert Ok(score) = grade.grade(key, log)
      Some(score)
    }
    _, _ -> None
  }
  let #(outcome, answer) = case status {
    Ok(run.Finished(run.Completed(answer))) -> #("completed", answer)
    Ok(run.Finished(other)) -> #(run.describe_outcome(other), "")
    Ok(other) -> #(string.inspect(other), "")
    Error(error) -> #(fabric.describe_error(error), "")
  }
  let replies = case snapshot.replies {
    run.EveryReply(replies) -> replies
    run.RepliesMissing(replies) -> replies
  }
  let cache_read = option.unwrap(snapshot.usage.cache_read_tokens, 0)
  let cache_write = option.unwrap(snapshot.usage.cache_write_tokens, 0)
  Row(
    task: task.name,
    arm: arm.name(arm),
    model: settings.model_name,
    round: settings.round,
    window: settings.window,
    success: case writes {
      Some(score) -> score.success
      None -> outcome == "completed" && task.check(task, answer)
    },
    outcome: string.slice(outcome, 0, 300),
    turns: snapshot.turns_used,
    input_tokens: snapshot.usage.input_tokens,
    cache_read_tokens: cache_read,
    cache_write_tokens: cache_write,
    output_tokens: snapshot.usage.output_tokens,
    unreported_replies: snapshot.usage.unreported_replies,
    cost: price.of(settings.model_name)
      |> option.from_result
      |> option.then(price.run_cost(_, snapshot.replies)),
    max_view: largest(sizes, 0),
    transcript: arm.estimate(snapshot.transcript),
    view_calls: list.fold(snapshot.transcript, 0, fn(total, message) {
      case message {
        AssistantMessage(turn) ->
          total
          + list.count(turn.calls, fn(call) { view.is_view_tool(call.name) })
        _ -> total
      }
    }),
    // A model call's duration includes the pacing gap; leave it out.
    model_ms: list.fold(replies, 0, fn(total, reply) {
      total + duration.to_milliseconds(reply.duration) - settings.gap_ms
    }),
    wall_ms: duration.to_milliseconds(wall),
    answer: string.slice(answer, 0, 300),
    writes:,
  )
}

/// The sandbox's `lua` tool over a workspace seeded with `files` for the
/// run `id`: the seed is saved as the run's latest tree, at turn 0, which
/// the first call restores. With it comes the function that stops the
/// sandbox and its store once the run is over. Each run names them anew,
/// so each leaves two atoms behind.
fn sandbox_tool(
  id: run.RunId,
  files: List(#(String, String)),
) -> #(tool.Tool(Nil), fn() -> Nil) {
  let trees = process.new_name("bench_trees")
  let assert Ok(Nil) = persistence.start_in_memory(trees)
  let kept = persistence.in_memory(trees)
  let seeded =
    workspace.restore(
      workspace.limits(),
      list.map(files, fn(file) { #(file.0, bit_array.from_string(file.1)) }),
    )
  let owner = run.id_to_string(id)
  let tree = workspace.tree(seeded)
  let assert Ok(Nil) =
    kept.save(
      persistence.Saved(
        owner:,
        root: owner,
        source: None,
        turn: 0,
        call: "seed",
        started_from: tree,
        tree:,
      ),
      workspace.files(seeded),
    )
  let name = process.new_name("bench_sandbox")
  let sandbox =
    fabric_sandbox.new(name)
    |> fabric_sandbox.with_persistence(kept)
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  #(fabric_sandbox.tool(sandbox), fn() {
    stop_named(name)
    stop_named(trees)
  })
}

/// Stops the process registered under `name`, which the caller started
/// linked.
fn stop_named(name: process.Name(message)) -> Nil {
  case process.named(name) {
    Ok(pid) -> {
      process.unlink(pid)
      process.kill(pid)
    }
    Error(Nil) -> Nil
  }
}

fn largest(sizes: Subject(Int), most: Int) -> Int {
  case process.receive(sizes, 0) {
    Ok(size) -> largest(sizes, int.max(most, size))
    Error(Nil) -> most
  }
}

pub fn to_json(row: Row) -> json.Json {
  json.object([
    #("task", json.string(row.task)),
    #("arm", json.string(row.arm)),
    #("model", json.string(row.model)),
    #("round", json.int(row.round)),
    #("window", json.int(row.window)),
    #("success", json.bool(row.success)),
    #("outcome", json.string(row.outcome)),
    #("turns", json.int(row.turns)),
    #("input_tokens", json.int(row.input_tokens)),
    #("cache_read_tokens", json.int(row.cache_read_tokens)),
    #("cache_write_tokens", json.int(row.cache_write_tokens)),
    #("output_tokens", json.int(row.output_tokens)),
    #("unreported_replies", json.int(row.unreported_replies)),
    #("cost_usd", json.nullable(row.cost, json.float)),
    #("max_view", json.int(row.max_view)),
    #("transcript", json.int(row.transcript)),
    #("view_calls", json.int(row.view_calls)),
    #("model_ms", json.int(row.model_ms)),
    #("wall_ms", json.int(row.wall_ms)),
    #("answer", json.string(row.answer)),
    ..writes_columns(row.writes)
  ])
}

/// The columns of a run's write grade, each `null` for a task without
/// writes. Claude Code's rows (`fabric_bench/refunds/claude_code`) end with
/// them too.
pub fn writes_columns(
  writes: Option(grade.Score),
) -> List(#(String, json.Json)) {
  let count = fn(count: fn(grade.Score) -> Int) {
    json.nullable(option.map(writes, count), json.int)
  }
  [
    #("refunds_correct", count(fn(score) { score.refunds_correct })),
    #("refunds_wrong", count(fn(score) { score.refunds_wrong })),
    #("refunds_missed", count(fn(score) { score.refunds_missed })),
    #("refunds_duplicate", count(fn(score) { score.refunds_duplicate })),
    #("rejected", count(fn(score) { score.rejected })),
    #("flags_right", count(fn(score) { score.flags_right })),
    #("flags_wrong", count(fn(score) { score.flags_wrong })),
    #("flags_missed", count(fn(score) { score.flags_missed })),
    #(
      "write_problems",
      json.nullable(writes, fn(score) {
        json.array(list.take(score.problems, 20), json.string)
      }),
    ),
  ]
}
