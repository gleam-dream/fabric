# Lead with a fresh follow-on run after a handover

<a id="adr-0026"></a>

Accepted by the owner's ruling on the review of the handover guidance, which
follows [ADR 0053 of gleam-dream/decisions](https://github.com/gleam-dream/decisions/blob/main/docs/adr/0053-a-follow-on-run-starts-fresh-from-the-world-as-it-is.md).
Supersedes the guidance in the "Continuing elsewhere" point of
[ADR 0021](0021-hand-a-call-over-by-policy-and-end-the-run.md#adr-0021) that a
follow-on run continues the handed-over run's history; the mechanism it
describes stands.

ADR 0021 led with continuing: `fabric.handover_history` returns the
handed-over run's transcript with the decision as the call's result, and
`input.continuation` takes it as the follow-on run's whole input. The README,
the usage example and the `handover_history` documentation all showed that
path first.

## Decision

- **A fresh follow-on run leads.** When the decision is recorded, the
  application starts a fresh follow-on run under its own id. Its input is
  built from the world as it is then, with the recorded decision in it. The
  README and `usage/handover` show this path first.
- **The policy still recognises the follow-on.** The follow-on run has the
  same agent and policy, so the policy denies the handed-over call there, from
  the run's context, instead of handing it over again.
- **Continuing stays, for short waits.** `fabric.handover_history` and
  `input.continuation` are unchanged and documented as the alternative when
  nothing the handed-over run read can have changed. Their documentation warns
  that a continued transcript carries every read of the waiting run, which may
  be stale. `usage/handover/continuation` keeps that path compiled and tested.
- No public interface changes.

## Rationale

- A decision can take days. A continuation carries every read the waiting run
  made into the follow-on run, however stale: a customer's address that
  changed overnight would be told from the old read.
- `input.continuation` takes no input beside the history, so the follow-on
  run cannot be given fresh state next to it without a change to Fabric. A
  fresh run needs no change.
- The cost is that the follow-on run loses the waiting run's reasoning. The
  decision and the application's own record of the handed-over call carry
  what it needs.

## Rejected alternatives

- **Keep leading with the continuation and document the drift.** Every
  application would then have to handle stale reads itself; the decisions
  repository's ADR 0053 rejected this for the same reason.
- **Remove `handover_history` and `input.continuation`.** For a short wait
  the continuation is still the simplest correct follow-on, and the model
  keeps its own reasoning.
