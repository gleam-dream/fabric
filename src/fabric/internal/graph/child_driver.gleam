//// Deployed child commands are never serialized. Each acts on a reserved
//// identity and is bounded separately from the parent's activity executor.

import fabric/graph/child
import gleam/erlang/process.{type Pid}

pub type Reservation {
  Start
  /// Recover existing work without rewriting unchanged, unclaimed waits.
  Discover
  Cancel
}

pub type Observation {
  Observe
  /// Cancellation observes the retained outcome without interpreting a
  /// business reply through application callbacks.
  Settle
}

/// Why a reservation did not reach its child.
pub type ReserveError {
  /// The child may exist or may yet be stored: the delegation is uncertain.
  Unavailable(String)
  /// No record holds the child and this driver will never store one, so
  /// nothing ran: the operation fails definitely.
  Refused(String)
}

pub fn describe(error: ReserveError) -> String {
  case error {
    Unavailable(reason) | Refused(reason) -> reason
  }
}

pub type Driver {
  Driver(
    store: fn() -> Result(Pid, Nil),
    reserve: fn(child.Parent, String, String, Reservation) ->
      Result(Nil, ReserveError),
    read: fn(child.Parent, String, Observation) ->
      Result(child.Progress, String),
  )
}
