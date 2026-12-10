# Let the model manage its view of the transcript

<a id="adr-0033"></a>

> **Superseded in part by [ADR 0044](0044-record-the-status-line-as-sent.md).**
> The status line is recorded as sent and stays in the view with its
> exchange; it is no longer kept out of the record and the latest request
> only.

Proposed with the change that adds it; the pull request's merge accepts it.
Fabric sends a run's whole transcript on every model turn, and a run whose
transcript outgrows the model's window ends. Context compaction was deferred
intent with one fixed rule: exhaustion never silently discards context.
Freehand (arXiv 2612.02442) measured the alternative on frontier models. It
gives the model a shell, its own transcript as a file it may edit, and a
one-line meter, and it scored higher than first-party harnesses at about half
their cost. An ablation that replaced self-management with threshold
compaction kept accuracy and raised cost by 7 to 19 percent. Weaker models did
better with the presets, so the choice belongs to the application.

## Decision

An agent may opt in to a model-managed view. The record is unchanged and
complete; the model receives a view derived from it.

- **Typed edits, recorded as actions.** The model edits through a fixed set
  of view tools (elide, condense, recall, note), not by rewriting the
  transcript. Each edit is an action in the record, and the view is the
  record with the edits applied. An allowed edit is settled by the
  controller in the step that admits it and never runs a task, so an edit
  is never uncertain; it still passes the policy and costs the model turn
  that made it. Recovery recomputes the view and needs no
  state of its own. Rejected: submitting a whole replacement transcript,
  because without a shell the model would write out the whole view to change
  part of it, and every malformed submission would need validation and
  revert; and compaction by the application alone, the preset the paper
  measured as more expensive.
- **Exchanges and the results inside them.** A condensation spans whole
  exchanges and removes them from the view; its summary is the condense
  call's own result, `[x1–x3 condensed] summary`, so the view never gains
  a message that neither the model nor the record made. An elision empties
  one exchange or one result inside it. Every
  view keeps calls paired with results by construction, which the three
  supported providers require. Rejected: editing any single message, which
  admits views a provider refuses.
- **Recall, as its own result.** Elided content stays recallable with its
  exact bytes, because the record already holds them, and recall returns it
  as the recall call's result at the end of the view. Content in place would
  break the cached prefix after it. Rejected: permanent elision, which
  discards what the record keeps for nothing.
- **Sized handles.** Each handle shows an approximate size fixed when the
  content first appears, so the model can choose what to cut without a turn
  spent asking, and the label never changes the cached prefix.
- **Notes are ordinary entries.** A note is a result whose content is the
  model's text. Rejected for now: a pinned scratchpad, paid at full price on
  every turn; the workspace in the sandbox package supplies a store outside
  the view.
- **Protected prompts.** The system prompt and the user messages are never
  edited: an elision names only results, and a condensation that would span
  a user message is refused. Exchanges are edited, imported or generated.
  The task statement is what a model must not lose track of. ADR 0034 lets a
  condensation span the earlier prompts and answers of imported history; the
  run's own prompt stays protected.
- **Overflow is elided and explained.** When the newest results would exceed
  the window, Fabric elides them with a stub that says so, and the model may
  recall them after freeing space. Fabric becomes a second author of edits:
  its elisions are recorded with the turn and persist like the model's, so
  a result does not reappear in place, breaking the cached prefix, once the
  model frees space. A result whose stub is no smaller than it is never
  elided. Rejected: recomputing overflow on every turn, which restores
  content in place as soon as there is room. When eliding the newest results is not
  enough, the run fails as when a provider rejects an oversized request,
  `Failed(ModelFailed)` of kind `Rejected`, without calling the model.
- **A pushed status line, formatted by the application.** Every request ends
  with facts about the run's standing, derived from the record and never
  recorded. The line is a user message of its own after the view, so every
  message of the view, the newest result included, is the same in the next
  request and stays in the cached prefix. Rejected: appending the line to
  the last message, which changes that message on the next request. The application formats it, because what a model should see (dollar
  cost, a cap) is the application's decision; the default prints the facts
  the paper measured. The paper found runtime instructions harmful, so the
  default carries none, and an application that adds them owns that choice.

## Consequences

- The transcript compaction entry in the pending ledger is replaced by a build
  entry for this design.
- Usage gains cache read and cache write counts, in llm_wire and Fabric, so
  the status line can report cached tokens; an unreported count stays absent.
- The agent declares the model's window, which overflow elision and the
  status line both need. The window bounds the input Fabric sends and
  reserves nothing for the reply or the status line; the application sets
  it below the provider's limit by its output cap.
- Every request of an agent with a view ends with a user message. Anthropic
  and OpenAI accept it after tool results; on Gemini it is a user turn of
  its own after the function responses.
- The record format gains view edits and their authors.
