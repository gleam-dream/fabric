//// The model-managed view and the status line through the public API: what
//// a model with a view receives, what the record keeps, policy over the view
//// tools, and recovery.

import fabric
import fabric/agent
import fabric/model.{
  type Message, AssistantMessage, AssistantTurn, FinalAnswer, ToolRequest,
  ToolResultMessage, Usage, UserMessage,
}
import fabric/policy
import fabric/run
import fabric/store
import fabric/support
import fabric/support/probe
import fabric/support/restart
import fabric/telemetry
import fabric/tool
import fabric/view
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should
import json/blueprint/codec
import sinal

// --- fixtures ------------------------------------------------------------------

const secret = "the secret data\nwith two lines"

fn fetch_tool() -> tool.Tool(Nil) {
  tool.define(
    "fetch",
    "Fetches a document.",
    {
      use <- codec.record
      use path <- codec.field("path", codec.string(), get: fn(path) { path })
      codec.build(path)
    },
    codec.string(),
  )
  |> tool.bind(fn(_, _, _path) { Ok(secret) }, fn(_: Nil) {
    tool.Explain("failed")
  })
}

fn results(messages: List(Message)) -> Int {
  list.count(messages, fn(message) {
    case message {
      ToolResultMessage(..) -> True
      _ -> False
    }
  })
}

fn usage() {
  Some(Usage(
    input_tokens: 100,
    output_tokens: 20,
    thought_tokens: None,
    cache_read_tokens: None,
    cache_write_tokens: None,
  ))
}

fn calling(id: String, name: String, arguments: String) -> model.Reply {
  ToolRequest(
    AssistantTurn(
      "",
      [model.tool_call(id:, name:, arguments_json: arguments)],
      None,
    ),
    usage(),
  )
}

/// Fetches, elides the fetched result, recalls it, then answers. Each
/// request's messages go to `seen`.
fn eliding_model(seen: Subject(List(Message))) -> model.Model {
  model.new(fn(request: model.Request) {
    process.send(seen, request.messages)
    Ok(case results(request.messages) {
      0 -> calling("c1", "fetch", "{\"path\":\"a\"}")
      1 -> calling("c2", view.elide_tool, "{\"handles\":[\"x1.1\"]}")
      2 -> calling("c3", view.recall_tool, "{\"handle\":\"x1.1\"}")
      _ -> FinalAnswer("done", usage())
    })
  })
}

fn view_agent(model: model.Model, policy: policy.Policy(Nil)) {
  agent.new("viewer", model, [fetch_tool()], policy)
  |> agent.with_view(100_000)
}

fn receive(seen: Subject(List(Message))) -> List(Message) {
  let assert Ok(messages) = process.receive(seen, 5000)
  messages
}

fn content_of(messages: List(Message), id: String) -> String {
  let assert Ok(content) =
    list.find_map(messages, fn(message) {
      case message {
        ToolResultMessage(call_id, content, []) if call_id == id -> Ok(content)
        _ -> Error(Nil)
      }
    })
  content
}

fn with_status(message: Message) -> Bool {
  case message {
    ToolResultMessage(_, text, _)
    | UserMessage(text)
    | model.StatusLine(text) -> string.contains(text, "[status]")
    AssistantMessage(_)
    | model.ElidedResultMessage(..)
    | model.CondensedMessage(..) -> False
  }
}

fn finish(run: fabric.Run(Nil, String)) -> run.Status(String) {
  let assert Ok(status) = fabric.await(run, within: duration.seconds(5))
  status
}

fn start(agent: agent.Agent(Nil, String)) -> fabric.Run(Nil, String) {
  let assert Ok(run) =
    fabric.start(
      support.store(),
      agent,
      id: run.new_id(),
      context: Nil,
      prompt: "read a",
      correlation: None,
    )
  run
}

// --- the view ------------------------------------------------------------------

pub fn a_model_that_elides_and_recalls_sees_its_view_test() {
  let seen = process.new_subject()
  let run =
    start(support.agent(view_agent(eliding_model(seen), policy.always_allow())))
  finish(run) |> should.equal(run.Finished(run.Completed("done")))

  let first = receive(seen)
  let assert [UserMessage("read a"), model.StatusLine(status)] = first
  string.starts_with(status, "[status] turn 1 · view ≈")
  |> should.be_true

  let fetched = receive(seen)
  content_of(fetched, "c1")
  |> string.starts_with("[x1 ≈")
  |> should.be_true
  string.contains(content_of(fetched, "c1"), secret) |> should.be_true

  let elided = receive(seen)
  content_of(elided, "c1")
  |> string.ends_with(
    "elided; view_recall {\"handle\": \"x1.1\"} brings it back",
  )
  |> should.be_true
  string.contains(content_of(elided, "c2"), "elided x1.1") |> should.be_true

  let recalled = receive(seen)
  // Nothing before the recall changed: the earlier request, its status
  // line included, is a prefix of the next (ADR 0044).
  list.take(recalled, list.length(elided)) |> should.equal(elided)
  let assert [ToolResultMessage("c2", _, []), model.StatusLine(_)] =
    list.drop(elided, list.length(elided) - 2)
  let assert Ok(#(_, body)) =
    string.split_once(content_of(recalled, "c3"), "\n")
  body |> should.equal(secret)

  // Every request ends with its status line, a message of its own, and
  // keeps the lines of the earlier requests; no other message carries one.
  list.index_map([first, fetched, elided, recalled], fn(messages, index) {
    list.filter(messages, with_status)
    |> list.length
    |> should.equal(index + 1)
    let assert Ok(model.StatusLine(last)) = list.last(messages)
    string.starts_with(last, "[status] ") |> should.be_true
  })
  Nil
}

pub fn the_record_keeps_the_transcript_without_labels_and_each_status_line_as_sent_test() {
  let seen = process.new_subject()
  let run =
    start(support.agent(view_agent(eliding_model(seen), policy.always_allow())))
  finish(run) |> should.equal(run.Finished(run.Completed("done")))
  let assert Ok(snapshot) = fabric.snapshot(run)
  let assert [UserMessage("read a"), ..] = snapshot.transcript
  content_of(snapshot.transcript, "c1") |> should.equal(secret)
  // Each reply records the line its request ended with, exactly as sent,
  // right before its assistant message.
  let sent =
    list.map([1, 2, 3, 4], fn(_) {
      let assert Ok(line) = list.last(receive(seen))
      line
    })
  list.filter(snapshot.transcript, with_status) |> should.equal(sent)
  list.window_by_2(snapshot.transcript)
  |> list.each(fn(pair) {
    case pair {
      #(model.StatusLine(_), next) -> {
        let assert AssistantMessage(_) = next
        Nil
      }
      _ -> Nil
    }
  })
  list.map(snapshot.actions, fn(action) { action.call.name })
  |> should.equal(["fetch", view.elide_tool, view.recall_tool])
}

pub fn the_policy_can_deny_a_view_tool_test() {
  let seen = process.new_subject()
  let deny_elision = fn(_context, action: policy.Action) {
    case action.name == view.elide_tool {
      True -> Ok(policy.Deny("keep everything"))
      False -> Ok(policy.Allow)
    }
  }
  let run = start(support.agent(view_agent(eliding_model(seen), deny_elision)))
  finish(run) |> should.equal(run.Finished(run.Completed("done")))
  let _ = receive(seen)
  let _ = receive(seen)
  let after = receive(seen)
  string.contains(content_of(after, "c1"), secret) |> should.be_true
  string.contains(content_of(after, "c2"), "keep everything") |> should.be_true
  let assert Ok(snapshot) = fabric.snapshot(run)
  let assert [_, run.ActionRecord(state: run.Denied(_), ..), _] =
    snapshot.actions
}

pub fn a_custom_status_line_formats_the_meter_test() {
  let seen = process.new_subject()
  let run =
    start(support.agent(
      view_agent(eliding_model(seen), policy.always_allow())
      |> agent.with_status_line(fn(meter: view.Meter) {
        "turn="
        <> int.to_string(meter.turn)
        <> " window="
        <> int.to_string(meter.window)
        <> " in="
        <> int.to_string(meter.usage.input_tokens)
      }),
    ))
  finish(run) |> should.equal(run.Finished(run.Completed("done")))
  receive(seen)
  |> should.equal([
    UserMessage("read a"),
    model.StatusLine("turn=1 window=100000 in=0"),
  ])
  let assert Ok(model.StatusLine("turn=2 window=100000 in=100")) =
    list.last(receive(seen))
}

pub fn a_status_line_of_nothing_appends_nothing_test() {
  let seen = process.new_subject()
  let run =
    start(support.agent(
      view_agent(eliding_model(seen), policy.always_allow())
      |> agent.with_status_line(fn(_) { "" }),
    ))
  finish(run) |> should.equal(run.Finished(run.Completed("done")))
  receive(seen) |> should.equal([UserMessage("read a")])
  // Nothing sent, nothing recorded.
  let assert Ok(snapshot) = fabric.snapshot(run)
  list.any(snapshot.transcript, with_status) |> should.be_false
}

pub fn a_crashing_status_line_fails_the_model_turn_test() {
  let seen = process.new_subject()
  let run =
    start(support.agent(
      view_agent(eliding_model(seen), policy.always_allow())
      |> agent.with_status_line(fn(_) { panic as "formatter broke" }),
    ))
  let assert run.Finished(run.Failed(run.ModelFailed(error))) = finish(run)
  model.error_kind(error) |> should.equal(model.Crashed)
  string.starts_with(model.error_detail(error), "model crashed")
  |> should.be_true
}

pub fn a_view_that_cannot_fit_its_window_ends_the_run_test() {
  let seen = process.new_subject()
  let run =
    start(support.agent(
      agent.new(
        "viewer",
        eliding_model(seen),
        [fetch_tool()],
        policy.always_allow(),
      )
      |> agent.with_view(10),
    ))
  let assert run.Finished(run.Failed(run.ModelFailed(error))) = finish(run)
  model.error_kind(error) |> should.equal(model.Rejected)
  process.receive(seen, 0) |> should.equal(Error(Nil))
}

pub fn an_agent_without_a_view_receives_its_transcript_test() {
  let seen = process.new_subject()
  let run =
    start(
      support.agent(agent.new(
        "plain",
        eliding_model(seen),
        [fetch_tool()],
        policy.always_allow(),
      )),
    )
  let _ = finish(run)
  receive(seen) |> should.equal([UserMessage("read a")])
  content_of(receive(seen), "c1") |> should.equal(secret)
}

// --- building ------------------------------------------------------------------

pub fn building_refuses_a_bad_view_test() {
  let model = model.new(fn(_) { Ok(FinalAnswer("x", None)) })
  let assert Error([agent.InvalidLimit(agent.ViewWindow, 0, 1, _)]) =
    support.build(
      agent.new("a", model, [], policy.always_allow()) |> agent.with_view(0),
    )
  support.build(
    agent.new("a", model, [], policy.always_allow())
    |> agent.with_status_line(fn(_) { "" }),
  )
  |> should.equal(Error([agent.StatusLineWithoutView]))
  let clashing =
    tool.define(view.note_tool, "Mine.", codec.string(), codec.string())
    |> tool.bind(fn(_, _, text) { Ok(text) }, fn(_: Nil) { tool.Explain("") })
  support.build(
    agent.new("a", model, [clashing], policy.always_allow())
    |> agent.with_view(1000),
  )
  |> should.equal(Error([agent.DuplicateToolName(view.note_tool)]))
}

pub fn the_view_tools_are_offered_beside_the_agents_own_test() {
  let tools = process.new_subject()
  let model =
    model.new(fn(request: model.Request) {
      process.send(tools, list.map(request.tools, fn(spec) { spec.name }))
      Ok(FinalAnswer("x", None))
    })
  let run =
    start(support.agent(
      agent.new("a", model, [fetch_tool()], policy.always_allow())
      |> agent.with_view(1000),
    ))
  let _ = finish(run)
  let assert Ok(names) = process.receive(tools, 1000)
  names
  |> should.equal([
    "fetch",
    view.elide_tool,
    view.condense_tool,
    view.recall_tool,
    view.note_tool,
  ])
}

// --- recovery ------------------------------------------------------------------

/// A run that elided a result loses its runner during its next model call;
/// the recovered run's model receives the same view.
pub fn recovery_restores_the_same_view_test() {
  let dir = restart.temp_dir()
  let probe = probe.new()
  let seen = process.new_subject()
  let silent = fn(spec) { agent.with_status_line(spec, fn(_) { "" }) }
  let blocking =
    model.new(fn(request: model.Request) {
      case results(request.messages) {
        0 -> Ok(calling("c1", "fetch", "{\"path\":\"a\"}"))
        1 -> Ok(calling("c2", view.elide_tool, "{\"handles\":[\"x1\"]}"))
        _ -> {
          process.send(seen, request.messages)
          probe.gate(probe, "model")
          Ok(FinalAnswer("never committed", None))
        }
      }
    })
  let #(owner, #(old, id)) =
    restart.owned(fn() {
      let store = support.directory(dir)
      let assert Ok(run) =
        fabric.start(
          store,
          support.agent(silent(view_agent(blocking, policy.always_allow()))),
          id: run.new_id(),
          context: Nil,
          prompt: "read a",
          correlation: None,
        )
      #(store, fabric.id(run))
    })
  let _ = probe.arrival(probe)
  let before = receive(seen)
  let runner = restart.runner(old, id)
  restart.crash(owner, old)
  case runner {
    Ok(pid) -> restart.gone(pid)
    Error(Nil) -> Nil
  }

  let answering =
    model.new(fn(request: model.Request) {
      process.send(seen, request.messages)
      Ok(FinalAnswer("done", None))
    })
  let assert Ok(run) =
    fabric.recover(
      support.directory(dir),
      support.agent(silent(view_agent(answering, policy.always_allow()))),
      Nil,
      id,
    )
  finish(run) |> should.equal(run.Finished(run.Completed("done")))
  receive(seen) |> should.equal(before)
  string.contains(content_of(before, "c1"), "elided;") |> should.be_true
  let assert Ok(snapshot) = fabric.snapshot(run)
  list.length(snapshot.actions) |> should.equal(2)
  restart.remove_dir(dir)
}

// --- Fabric's elisions ------------------------------------------------------------

fn repeating_tool() -> tool.Tool(Nil) {
  tool.define(
    "fetch",
    "Fetches a document.",
    {
      use <- codec.record
      use path <- codec.field("path", codec.string(), get: fn(path) { path })
      codec.build(path)
    },
    codec.string(),
  )
  |> tool.bind(fn(_, _, path) { Ok(string.repeat(path, 12_000)) }, fn(_: Nil) {
    tool.Explain("failed")
  })
}

/// A result Fabric elided for the window stays elided after the model has
/// freed space, until the model recalls it; the recall brings it back once.
pub fn a_fabric_elision_persists_until_the_model_recalls_it_test() {
  let seen = process.new_subject()
  let model =
    model.new(fn(request: model.Request) {
      process.send(seen, request.messages)
      Ok(case results(request.messages) {
        0 -> calling("c1", "fetch", "{\"path\":\"p\"}")
        1 -> calling("c2", "fetch", "{\"path\":\"q\"}")
        2 -> calling("c3", view.elide_tool, "{\"handles\":[\"x1\"]}")
        3 -> calling("c4", view.recall_tool, "{\"handle\":\"x2.1\"}")
        _ -> FinalAnswer("done", usage())
      })
    })
  let run =
    start(support.agent(
      agent.new("viewer", model, [repeating_tool()], policy.always_allow())
      |> agent.with_view(5000),
    ))
  finish(run) |> should.equal(run.Finished(run.Completed("done")))
  let _ = receive(seen)
  let _ = receive(seen)
  let by_fabric = fn(messages, id) {
    string.contains(content_of(messages, id), "elided by Fabric")
  }
  let overflowed = receive(seen)
  by_fabric(overflowed, "c2") |> should.be_true
  string.contains(content_of(overflowed, "c1"), "ppp") |> should.be_true
  // The model frees space; Fabric's stub stays.
  let freed = receive(seen)
  string.contains(content_of(freed, "c1"), "elided;") |> should.be_true
  by_fabric(freed, "c2") |> should.be_true
  // The recall brings the content back once, as its own result.
  let recalled = receive(seen)
  by_fabric(recalled, "c2") |> should.be_true
  string.contains(content_of(recalled, "c4"), string.repeat("q", 12_000))
  |> should.be_true
  list.count(recalled, fn(message) {
    case message {
      ToolResultMessage(_, content, _) -> string.contains(content, "qqqq")
      _ -> False
    }
  })
  |> should.equal(1)
}

/// The call ids of `run`'s tools that were dispatched to a task while
/// `body` ran.
fn dispatched_during(
  body: fn() -> fabric.Run(Nil, String),
) -> #(fabric.Run(Nil, String), List(String)) {
  let seen = process.new_subject()
  let attachment =
    sinal.observe(
      telemetry.tool_dispatched(),
      fn(_, m: telemetry.ToolDispatched) {
        process.send(seen, #(m.action.run, m.action.call_id))
      },
    )
  let run = body()
  let _ = sinal.detach(attachment)
  let id = run.id_to_string(fabric.id(run))
  let ids =
    drain(seen, [])
    |> list.filter(fn(event) { event.0 == id })
    |> list.map(fn(event) { event.1 })
  #(run, ids)
}

fn drain(seen: Subject(a), acc: List(a)) -> List(a) {
  case process.receive(seen, 0) {
    Ok(event) -> drain(seen, [event, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}

/// A view edit is settled by the controller when the policy allows it: it
/// is never dispatched to a task, so it can never be uncertain.
pub fn view_edits_are_settled_without_a_task_test() {
  let seen = process.new_subject()
  let #(run, dispatched) =
    dispatched_during(fn() {
      let run =
        start(
          support.agent(view_agent(eliding_model(seen), policy.always_allow())),
        )
      finish(run) |> should.equal(run.Finished(run.Completed("done")))
      run
    })
  dispatched |> should.equal(["c1"])
  let assert Ok(snapshot) = fabric.snapshot(run)
  let assert [_, elide, recall] = snapshot.actions
  elide.state |> should.equal(run.Succeeded("\"\"", []))
  recall.state |> should.equal(run.Succeeded("\"\"", []))
  elide.replays |> should.equal(0)
}

/// An edit the policy holds for approval is settled in the step that
/// approves it: once `approve` returns, the edit is recorded as succeeded
/// while the next model call has not returned, and no task ran it.
pub fn an_approved_view_edit_settles_in_the_approving_step_test() {
  let probe = probe.new()
  let model =
    model.new(fn(request: model.Request) {
      case results(request.messages) {
        0 -> Ok(calling("c1", "fetch", "{\"path\":\"a\"}"))
        1 -> Ok(calling("c2", view.elide_tool, "{\"handles\":[\"x1.1\"]}"))
        _ -> {
          probe.gate(probe, "model")
          Ok(FinalAnswer("done", None))
        }
      }
    })
  let reviewed = fn(_context, action: policy.Action) {
    case action.name == view.elide_tool {
      True -> Ok(policy.RequireApproval(run.Requirement("view", 1)))
      False -> Ok(policy.Allow)
    }
  }
  let #(run, dispatched) =
    dispatched_during(fn() {
      let run = start(support.agent(view_agent(model, reviewed)))
      let assert run.Suspended([pending], []) = finish(run)
      let assert Ok(_) =
        fabric.approve(
          run,
          pending.reference,
          proof: support.proof(pending.reference, support.reviewer("alice")),
          context: Nil,
        )
      let arrival = probe.arrival(probe)
      let assert Ok(snapshot) = fabric.snapshot(run)
      let assert [_, elide] = snapshot.actions
      elide.state |> should.equal(run.Succeeded("\"\"", []))
      list.length(elide.approvals) |> should.equal(1)
      elide.replays |> should.equal(0)
      probe.release(arrival)
      finish(run) |> should.equal(run.Finished(run.Completed("done")))
      run
    })
  dispatched |> should.equal(["c1"])
  let assert Ok(snapshot) = fabric.snapshot(run)
  list.map(snapshot.actions, fn(action) { action.call.name })
  |> should.equal(["fetch", view.elide_tool])
}

/// A run whose view Fabric overflowed, and whose model then freed space,
/// loses its runner during its next model call; the recovered run's model
/// still sees Fabric's stub, because the elision is in the record.
pub fn recovery_keeps_a_fabric_elision_test() {
  let dir = restart.temp_dir()
  let probe = probe.new()
  let seen = process.new_subject()
  let by_fabric = fn(messages, id) {
    string.contains(content_of(messages, id), "elided by Fabric")
  }
  let blocking =
    model.new(fn(request: model.Request) {
      case results(request.messages) {
        0 -> Ok(calling("c1", "fetch", "{\"path\":\"p\"}"))
        1 -> Ok(calling("c2", "fetch", "{\"path\":\"q\"}"))
        2 -> Ok(calling("c3", view.elide_tool, "{\"handles\":[\"x1\"]}"))
        _ -> {
          process.send(seen, request.messages)
          probe.gate(probe, "model")
          Ok(FinalAnswer("never committed", None))
        }
      }
    })
  let viewer = fn(model) {
    agent.new("viewer", model, [repeating_tool()], policy.always_allow())
    |> agent.with_view(5000)
    |> agent.with_status_line(fn(_) { "" })
  }
  let #(owner, #(old, id)) =
    restart.owned(fn() {
      let store = support.directory(dir)
      let assert Ok(run) =
        fabric.start(
          store,
          support.agent(viewer(blocking)),
          id: run.new_id(),
          context: Nil,
          prompt: "read a",
          correlation: None,
        )
      #(store, fabric.id(run))
    })
  let _ = probe.arrival(probe)
  let before = receive(seen)
  string.contains(content_of(before, "c1"), "elided;") |> should.be_true
  by_fabric(before, "c2") |> should.be_true
  let runner = restart.runner(old, id)
  restart.crash(owner, old)
  case runner {
    Ok(pid) -> restart.gone(pid)
    Error(Nil) -> Nil
  }

  let answering =
    model.new(fn(request: model.Request) {
      process.send(seen, request.messages)
      Ok(FinalAnswer("done", None))
    })
  let assert Ok(run) =
    fabric.recover(
      support.directory(dir),
      support.agent(viewer(answering)),
      Nil,
      id,
    )
  finish(run) |> should.equal(run.Finished(run.Completed("done")))
  let after = receive(seen)
  after |> should.equal(before)
  by_fabric(after, "c2") |> should.be_true
  restart.remove_dir(dir)
}

// --- recorded status lines (ADR 0044) --------------------------------------------

fn status_lines(messages: List(Message)) -> List(String) {
  list.filter_map(messages, fn(message) {
    case message {
      model.StatusLine(text) -> Ok(text)
      _ -> Error(Nil)
    }
  })
}

/// A call that fails records no line; the retry sends a line formatted
/// anew, and that line is the one its reply records.
pub fn a_failed_attempt_records_no_line_and_the_retry_formats_anew_test() {
  let lines = probe.new()
  let seen = process.new_subject()
  let failing =
    model.new(fn(request: model.Request) {
      process.send(seen, request.messages)
      case probe.tick(lines, "call") {
        1 -> Error(model.error(model.Overloaded, "busy"))
        _ -> Ok(FinalAnswer("done", usage()))
      }
    })
  let run =
    start(support.agent(
      view_agent(failing, policy.always_allow())
      |> agent.with_model_retry_delay(duration.milliseconds(1))
      |> agent.with_status_line(fn(_) {
        "[status] attempt " <> int.to_string(probe.tick(lines, "line"))
      }),
    ))
  finish(run) |> should.equal(run.Finished(run.Completed("done")))
  status_lines(receive(seen)) |> should.equal(["[status] attempt 1"])
  status_lines(receive(seen)) |> should.equal(["[status] attempt 2"])
  let assert Ok(snapshot) = fabric.snapshot(run)
  status_lines(snapshot.transcript) |> should.equal(["[status] attempt 2"])
}

/// The messages a run generated, its final view and a handover's history
/// leave the recorded lines out.
pub fn generated_messages_and_the_final_view_leave_lines_out_test() {
  let seen = process.new_subject()
  let run =
    start(support.agent(view_agent(eliding_model(seen), policy.always_allow())))
  finish(run) |> should.equal(run.Finished(run.Completed("done")))
  let assert Ok(snapshot) = fabric.snapshot(run)
  { status_lines(snapshot.transcript) != [] } |> should.be_true
  let assert Some(final) = snapshot.view
  status_lines(final) |> should.equal([])
  let assert Ok(generated) = fabric.generated_messages(run)
  status_lines(generated) |> should.equal([])
}

/// A writer before version 12 still sends the line but records none, and
/// refuses nothing.
pub fn a_writer_before_version_12_sends_the_line_unrecorded_test() {
  let seen = process.new_subject()
  let assert Ok(runs) =
    store.with_record_version(
      store.in_memory(process.new_name("status-writer-11")),
      11,
    )
  let runs = support.started(runs)
  let assert Ok(run) =
    fabric.start(
      runs,
      support.agent(view_agent(eliding_model(seen), policy.always_allow())),
      id: run.new_id(),
      context: Nil,
      prompt: "read a",
      correlation: None,
    )
  finish(run) |> should.equal(run.Finished(run.Completed("done")))
  let assert [_] = status_lines(receive(seen))
  let assert Ok(snapshot) = fabric.snapshot(run)
  status_lines(snapshot.transcript) |> should.equal([])
}
