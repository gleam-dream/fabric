# Continue a conversation from its view

<a id="adr-0034"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
A conversation spans runs: the application stores what a run generated and
starts the next run with that history, and a handed-over run continues the
same way. With a model-managed view (ADR 0033), a run's record can be many
times larger than its final view. Continuing from the record hands the next
run a history that may not fit its window before its first turn, and makes the
application trim it, which is the job the view gave the model.

## Decision

A follow-on run continues from the earlier run's final view.

- `generated_messages` and `handover_history` return the run's messages as its
  final view shows them, stubs, condensations and notes included. An agent
  without a view is unchanged.
- The view may condense imported history as well as the run's own exchanges,
  the earlier prompts and answers inside it included, so the next run starts
  from the whole final view, which replaces the history the application stored
  rather than being appended to it. The run's own prompt stays protected.
- The history format gains the stubs and condensations of a view. Each names
  the run whose record holds what it stands for, so recall in a later run reads
  that record while the store retains it, and answers that the content is no
  longer retained once it is pruned.
- A history written before views existed stays readable.

Rejected: continuing from the record, because the next run can start over its
window; and continuing from the view with stubs that no longer recall, because
a long conversation would lose detail at every boundary between runs although
the store still holds it.

## Consequences

- Runs of one conversation are coupled through retention: a later run's
  recall depends on the earlier record. Retention policy now affects what a
  model can recall, never what it did.
- `fabric.snapshot` still returns the whole record, for audit and training
  data.
- The change to `generated_messages` and `handover_history` breaks callers that
  assumed record messages; there is no compatibility mode.
