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
- The history format gains the stubs and condensations of a view. A stub is
  the result of its call; a condensation is the result of the condense call
  that made it, as in the view (ADR 0033), so the condensed exchanges are gone
  and no message stands in for them. Each names the run whose record holds
  what it stands for, so recall in a later run reads that record while the
  store retains it, and answers that the content is no longer retained once
  it is pruned. A model without a view receives a stub as the result
  `[result elided]` and a condensation as the result `[condensed] summary`.
- A recall reads only runs in its scope. The application sets the scope with
  `agent.with_recall_scope`, from the run's context and the run named; without
  one, a run recalls only from runs of its own family, the runs with its root.
  A recall outside the scope is answered and recorded as content that is not
  available, the same answer whether or not the store holds the run, so a
  history forged to name another tenant's run reads nothing and learns
  nothing. A conversation whose runs are separate root runs therefore sets a
  scope to recall across them.
- A history written before views existed stays readable.

Rejected: continuing from the record, because the next run can start over its
window; continuing from the view with stubs that no longer recall, because a
long conversation would lose detail at every boundary between runs although
the store still holds it; and recall of any run the store holds, because
application history is input the application may not fully control, and a
stub is a run id Fabric would read on its say.

## Consequences

- Runs of one conversation are coupled through retention: a later run's
  recall depends on the earlier record. Retention policy now affects what a
  model can recall, never what it did.
- `fabric.snapshot` still returns the whole record, for audit and training
  data.
- The change to `generated_messages` and `handover_history` breaks callers that
  assumed record messages; there is no compatibility mode.
- A run whose input holds a stub or a condensation needs record version 11,
  so nodes keep writing version 10 until every node reads 11.
