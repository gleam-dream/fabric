//// A run and its sub-agent runs, read and recovered together.
////
//// A parent's record names each active child run on its delegation
//// (`ActionRecord.child`), and each child is its own record in the same
//// store. Nothing mirrors a child's state into its parent: the family's
//// status is read from every record, so a child's pending approvals are
//// the parent's pending approvals without a second owner of the decision.

import fabric/internal/budget/admission as capacity
import fabric/internal/budget/bootstrap
import fabric/internal/controller.{type State}
import fabric/internal/observe
import fabric/internal/registry
import fabric/internal/run_id
import fabric/internal/runner.{type ReadError, type Setup}
import fabric/internal/store
import fabric/run.{type ActionId, type PendingApproval, type Status}
import fabric/store/backend
import gleam/list
import gleam/option.{None, Some}
import gleam/result

/// A run's record and its active child runs, recursively.
pub type Node {
  Node(id: String, entry: store.Entry, state: State, children: List(Child))
}

pub type Child {
  Child(action: ActionId, id: String, node: Result(Node, ReadError))
}

/// Reads `id` and its active descendants. Records are read one by one, so
/// a caller that needs a consistent picture compares two reads
/// (`fingerprint`).
pub fn load(store: store.Store, id: String) -> Result(Node, ReadError) {
  use #(entry, state) <- result.map(runner.load(store, id))
  with_children(store, id, entry, state)
}

/// `load`, read again while the family reads `Unattended`. Records are read
/// one by one, so a child can end, and its parent move on, between the
/// reads of one load: the family is unattended only when a second read
/// finds it unchanged. A family that keeps changing is read at most
/// `retries` more times.
pub fn load_settled(store: store.Store, id: String) -> Result(Node, ReadError) {
  use node <- result.try(load(store, id))
  settle(store, node, retries)
}

/// `node`, or a later read of its family when it reads `Unattended` and a
/// second read finds it changed (see `load_settled`).
pub fn settle(
  store: store.Store,
  node: Node,
  tries: Int,
) -> Result(Node, ReadError) {
  case status(node) {
    run.Unattended if tries > 0 ->
      case load(store, node.id) {
        Ok(again) if again == node -> Ok(node)
        Ok(again) -> settle(store, again, tries - 1)
        Error(problem) -> Error(problem)
      }
    _ -> Ok(node)
  }
}

const retries = 3

/// `state` of `id` with its active descendants read now. A record under a
/// child id that does not name the delegation as its parent is not the
/// child: it reads as corrupt, and none of its approvals, arguments or
/// status are reported as the family's (`runner.load_child`).
pub fn with_children(
  store: store.Store,
  id: String,
  entry: store.Entry,
  state: State,
) -> Node {
  let children =
    list.map(controller.active_children(state), fn(active) {
      let #(action, _, child) = active
      Child(action, child, load_attached(store, id, action, child))
    })
  Node(id, entry, state, children)
}

fn load_attached(
  store: store.Store,
  parent: String,
  action: ActionId,
  child: String,
) -> Result(Node, ReadError) {
  use #(entry, state) <- result.map(runner.load_child(
    store,
    parent,
    action,
    child,
  ))
  with_children(store, child, entry, state)
}

/// What a family is doing, and whether everything in flight has an owner
/// this store knows.
pub type View {
  View(status: Status(String), driven: Bool)
}

/// The family's status: finished or working as the run itself is; a run
/// waiting only on its children works while any child works (or has ended
/// and is still delivering its end), and is otherwise suspended on its own
/// and its children's approvals and uncertain effects.
pub fn view(node: Node) -> View {
  case controller.status(node.state) {
    run.Finished(_) as finished -> View(finished, True)
    // The record alone never reads unattended: this is where the store's
    // runners are consulted.
    run.Working | run.Unattended ->
      View(run.Working, runner.driven(node.entry, node.state))
    run.Suspended(approvals, uncertain) -> {
      let views = list.map(node.children, child_view)
      case list.any(views, fn(view) { view.status == run.Working }) {
        True -> View(run.Working, list.all(views, fn(view) { view.driven }))
        False ->
          View(
            run.Suspended(
              list.append(
                approvals,
                list.flat_map(views, fn(view) {
                  case view.status {
                    run.Suspended(approvals, _) -> approvals
                    _ -> []
                  }
                }),
              ),
              list.append(
                uncertain,
                list.flat_map(views, fn(view) {
                  case view.status {
                    run.Suspended(_, uncertain) -> uncertain
                    _ -> []
                  }
                }),
              ),
            ),
            True,
          )
      }
    }
  }
}

/// The family's status as a caller sees it: work in flight that no runner
/// of this store drives is `Unattended`.
pub fn status(node: Node) -> Status(String) {
  case view(node) {
    View(run.Working, False) -> run.Unattended
    View(status, _) -> status
  }
}

fn child_view(child: Child) -> View {
  case child.node {
    // A child that was never stored, or cannot be read, waits for
    // recovery.
    Error(_) -> View(run.Working, False)
    Ok(node) ->
      case view(node) {
        // Ended but not yet applied to the parent: its runner is
        // delivering it, or the delivery was lost.
        View(run.Finished(_), _) ->
          View(run.Working, runner.driven(node.entry, node.state))
        other -> other
      }
  }
}

/// The pending approvals of a run and of its active descendants, the run's
/// own first. They can be answered while other work still runs.
pub fn pending(node: Node) -> List(PendingApproval) {
  list.append(
    own_pending(node.state),
    list.flat_map(node.children, fn(child) {
      case child.node {
        Ok(node) -> pending(node)
        Error(_) -> []
      }
    }),
  )
}

pub fn own_pending(state: State) -> List(PendingApproval) {
  case state.phase {
    controller.Acting(_, actions) ->
      list.filter_map(actions, fn(action) {
        case action.state {
          run.AwaitingApproval(requirement, revision, expires) ->
            Ok(run.PendingApproval(
              run.ApprovalRef(
                run_id.from_string(state.run),
                action.id,
                requirement,
                revision,
              ),
              action.call.name,
              action.call.arguments_json,
              expires,
            ))
          _ -> Error(Nil)
        }
      })
    _ -> []
  }
}

/// Every record of the family with its revision and whether this store
/// knows a runner for it: two equal fingerprints read one after the other
/// saw one consistent family.
pub fn fingerprint(node: Node) -> List(#(String, Int, Bool)) {
  [
    #(node.id, node.entry.revision, runner.driven(node.entry, node.state)),
    ..list.flat_map(node.children, fn(child) {
      case child.node {
        Ok(node) -> fingerprint(node)
        Error(_) -> [#(child.id, 0, False)]
      }
    })
  ]
}

/// Every run id of the family.
pub fn ids(node: Node) -> List(String) {
  [
    node.id,
    ..list.flat_map(node.children, fn(child) {
      case child.node {
        Ok(node) -> ids(node)
        Error(_) -> [child.id]
      }
    })
  ]
}

/// The setup of `target`, a descendant of `id` (or `id` itself), found by
/// following `target`'s parent links up to `id`. Each link must be
/// reciprocal: the child's record names the delegation as its parent and
/// the parent's record, current or past, names the child on that
/// delegation. A run stored under a child id that names another parent is
/// not reached.
pub fn locate(
  setup: Setup(context),
  id: String,
  target: String,
) -> Result(Setup(context), ReadError) {
  case id == target {
    True -> Ok(setup)
    False -> {
      use links <- result.try(lineage(setup.store, id, target, 64, []))
      list.try_fold(links, setup, fn(setup, link) {
        let #(parent, action) = link
        runner.child_setup(setup, action.call.name, parent, action.id)
        |> result.replace_error(
          runner.Incompatible([
            run.ToolNotRegistered(action.id, action.call.name),
          ]),
        )
      })
    }
  }
}

/// The delegations from `root` down to `target`, outermost first, read
/// from `target` upwards through at most `left` links.
fn lineage(
  store: store.Store,
  root: String,
  target: String,
  left: Int,
  below: List(#(String, run.ActionRecord)),
) -> Result(List(#(String, run.ActionRecord)), ReadError) {
  use #(_, state) <- result.try(runner.load(store, target))
  case state.parent, left > 0 {
    Some(run.AgentParent(parent, action)), True -> {
      let parent = run.id_to_string(parent)
      use #(_, parent_state) <- result.try(runner.load(store, parent))
      let link =
        list.find(actions(parent_state), fn(record) {
          record.id == action
          && record.child == Some(run_id.from_string(target))
        })
      case link, parent == root {
        Error(Nil), _ -> Error(runner.NotFound)
        Ok(record), True -> Ok([#(parent, record), ..below])
        Ok(record), False ->
          lineage(store, root, parent, left - 1, [#(parent, record), ..below])
      }
    }
    _, _ -> Error(runner.NotFound)
  }
}

fn actions(state: State) -> List(run.ActionRecord) {
  case state.phase {
    controller.Acting(_, actions) | controller.Stopping(actions:, ..) ->
      list.append(state.history, actions)
    controller.AwaitingModel(_)
    | controller.Ended(_)
    | controller.NeverStarted -> state.history
  }
}

/// Whether every ancestor of the run `id` still accepts its work: `False`
/// when `id` has not ended but an ancestor is stopping or has ended.
/// Cancelling an ancestor wins over answering or reconciling a descendant,
/// whose end nobody waits for any more. A run that ended refuses commands
/// itself, with a more precise reason.
pub fn ancestors_open(
  store: store.Store,
  id: String,
) -> Result(Bool, ReadError) {
  use #(_, state) <- result.try(runner.load(store, id))
  case state.phase {
    controller.Ended(_) | controller.NeverStarted -> Ok(True)
    _ -> runner.read_ancestors(store, state.run, state.parent, 64, 0)
  }
}

pub type TakeOverError {
  TakeOverUnreadable(ReadError)
  TakeOverContended
  /// The runner that was to take the run over could not build its agent;
  /// nothing was written.
  TakeOverUnbuildable(String)
}

/// Takes over the run `id` if work is in flight and no runner in this store
/// drives it, then does the same for its children: a child that was never
/// stored is started (or, when an answer approved its start, the approval
/// is asked for again: the context that passed its recheck is gone), a
/// child that ended (and whose end the parent missed) is applied to the
/// parent, an active child is taken over in turn, and a child that cannot
/// be read or continued is an uncertain effect of the parent's delegation.
pub fn take_over(
  setup: Setup(context),
  id: String,
  tries: Int,
) -> Result(Nil, TakeOverError) {
  use loaded <- result.try(
    runner.load_checked(setup, id) |> result.map_error(TakeOverUnreadable),
  )
  take_over_loaded(setup, id, loaded, tries)
}

/// Why a caller cannot open or recover a run by naming its id.
pub type NamedError {
  NamedUnreadable(ReadError)
  /// The run is a sub-agent run: it is reached and recovered only through
  /// its family, whose root run is `root`.
  NamedSubAgent(root: String)
}

/// The stored run `id`, named by a caller (`fabric.open`, `fabric.recover`)
/// rather than reached through its family. A sub-agent run is refused before
/// its record is checked against `setup`'s agent: its runner could deliver
/// its end to its agent parent only if it were reached through that family.
pub fn load_named(
  setup: Setup(context),
  id: String,
) -> Result(#(store.Entry, State), NamedError) {
  use loaded <- result.try(
    runner.load(setup.store, id) |> result.map_error(NamedUnreadable),
  )
  case loaded.1.parent {
    Some(run.AgentParent(..)) -> Error(NamedSubAgent(root: loaded.1.root))
    Some(run.GraphParent(..)) | Some(run.GraphBranch(..)) | None ->
      runner.check(setup, loaded) |> result.map_error(NamedUnreadable)
  }
}

/// `take_over` of a record already loaded and checked (`load_named`). A
/// write conflict reads the record again.
pub fn take_over_loaded(
  setup: Setup(context),
  id: String,
  loaded: #(store.Entry, State),
  tries: Int,
) -> Result(Nil, TakeOverError) {
  let #(entry, state) = loaded
  case
    runner.live_runner(entry, state),
    runner.held_elsewhere(entry),
    controller.needs_runner(state) || bootstrap.pending(state.family_budget)
  {
    // Leases belong to runs, not families. Leave this foreign runner
    // alone, but recover eligible children through the root's setup.
    None, True, _ -> {
      reattach(setup, id)
      Ok(Nil)
    }
    Some(_), _, _ -> {
      reattach(setup, id)
      Ok(Nil)
    }
    // Nothing in flight: an approval request whose deadline passed is
    // expired here, so that a recovery or the sweeper moves the run on.
    None, False, False -> {
      let expired = case runner.clocked(setup.env, setup.store) {
        Ok(env) -> controller.has_expired_approvals(env, state)
        // The store's clock cannot be read: nothing is judged expired now.
        Error(_) -> False
      }
      case expired {
        True -> {
          let _ =
            runner.command(setup, id, setup.env, controller.ExpireApprovals, 3)
          Nil
        }
        False -> Nil
      }
      reattach(setup, id)
      Ok(Nil)
    }
    None, False, True -> {
      use env <- result.try(
        runner.clocked(setup.env, setup.store)
        |> result.map_error(fn(error) {
          TakeOverUnreadable(runner.StoreFailed(error))
        }),
      )
      let #(next, effects) = case controller.needs_runner(state) {
        True -> controller.recover(env, state)
        // Cancellation can land before budget initialization finishes. Seal
        // that bookkeeping without reviving any completed or canceled work.
        False -> #(state, [])
      }
      case runner.launch(setup, Some(#(entry.revision, state)), next, effects) {
        Ok(_) -> {
          case entry.holding {
            store.HeldElsewhere(owner:, ..) -> observe.taken_over(next, owner)
            store.HeldHere | store.Unheld -> Nil
          }
          reattach(setup, id)
          Ok(Nil)
        }
        // Another node claimed the lease meanwhile: the run is left to it.
        Error(runner.WriteFailed(backend.LeaseRefused(_))) -> Ok(Nil)
        Error(runner.WriteFailed(backend.Conflict(_))) if tries > 1 ->
          take_over(setup, id, tries - 1)
        Error(runner.WriteFailed(backend.Conflict(_))) ->
          Error(TakeOverContended)
        Error(runner.WriteFailed(error)) ->
          Error(TakeOverUnreadable(runner.StoreFailed(error)))
        Error(runner.Unbuildable(reason)) -> Error(TakeOverUnbuildable(reason))
      }
    }
  }
}

/// Reattaches the delegated children of `id` (see `take_over`). A live
/// stopping parent cancels its children, but may lose a child runner
/// during settlement; that child's expired lease can be recovered here.
fn reattach(setup: Setup(context), id: String) -> Nil {
  case runner.load(setup.store, id) {
    Error(_) -> Nil
    Ok(#(_, state)) ->
      case state.phase {
        controller.Acting(_, actions) ->
          list.each(actions, fn(action) {
            case action.state, action.child {
              run.Delegated, Some(child) ->
                reattach_child(setup, state, action, run.id_to_string(child))
              _, _ -> Nil
            }
          })
        controller.Stopping(..) -> reattach_stopping(setup, state)
        _ -> Nil
      }
  }
}

fn reattach_stopping(setup: Setup(context), parent: State) -> Nil {
  list.each(controller.active_children(parent), fn(child) {
    let #(action, name, id) = child
    case runner.child_setup(setup, name, parent.run, action) {
      Error(Nil) -> Nil
      Ok(child_setup) ->
        case
          runner.load_child(setup.store, parent.run, action, id)
          |> result.try(fn(_) { runner.load_checked(child_setup, id) })
        {
          Ok(#(_, controller.State(phase: controller.Stopping(..), ..))) -> {
            let _ = take_over(child_setup, id, 3)
            Nil
          }
          Ok(#(_, state)) ->
            case controller.child_result(state) {
              Ok(outcome) -> runner.notify_parent(child_setup, outcome)
              Error(Nil) -> Nil
            }
          // The parent's cancellation worker handles unreadable or
          // missing children. A scan never starts them under a stop.
          Error(_) -> Nil
        }
    }
  })
}

fn reattach_child(
  setup: Setup(context),
  parent: State,
  action: run.ActionRecord,
  child: String,
) -> Nil {
  case runner.child_setup(setup, action.call.name, parent.run, action.id) {
    // The compatibility check refuses a parent whose delegation is gone.
    Error(Nil) -> Nil
    Ok(child_setup) ->
      case runner.load_child(setup.store, parent.run, action.id, child) {
        Error(runner.NotFound) if action.approvals != [] ->
          runner.notify_parent(child_setup, controller.ChildMissing)
        Error(runner.NotFound) ->
          case runner.reserve_child(setup, parent, action.id, child) {
            Error(capacity.Unavailable(_)) -> Nil
            Error(capacity.Limited(reason)) -> {
              let _ =
                runner.command(
                  setup,
                  parent.run,
                  setup.env,
                  controller.FamilyBudgetReached(reason),
                  8,
                )
              Nil
            }
            Error(capacity.Closed) -> {
              let _ =
                runner.command(
                  setup,
                  parent.run,
                  setup.env,
                  controller.Cancel,
                  8,
                )
              Nil
            }
            Ok(Nil) ->
              case
                registry.prompt(
                  setup.env.registry,
                  action.call.name,
                  action.call.arguments_json,
                )
              {
                Ok(prompt) -> {
                  let #(state, effects) =
                    runner.child_state(
                      child_setup,
                      child,
                      prompt,
                      parent,
                      action.id,
                    )
                  let _ = runner.launch(child_setup, None, state, effects)
                  Nil
                }
                Error(detail) ->
                  runner.notify_parent(
                    child_setup,
                    controller.ChildLost(detail),
                  )
              }
          }
        Error(problem) ->
          runner.notify_parent(
            child_setup,
            controller.ChildLost(runner.describe_read(problem)),
          )
        Ok(#(_, state)) ->
          case controller.child_result(state) {
            Ok(result) -> runner.notify_parent(child_setup, result)
            Error(Nil) ->
              case take_over(child_setup, child, 3) {
                // Nothing was written: recovery tries it again.
                Ok(Nil)
                | Error(TakeOverContended)
                | Error(TakeOverUnbuildable(_)) -> Nil
                Error(TakeOverUnreadable(problem)) ->
                  runner.notify_parent(
                    child_setup,
                    controller.ChildLost(runner.describe_read(problem)),
                  )
              }
          }
      }
  }
}
