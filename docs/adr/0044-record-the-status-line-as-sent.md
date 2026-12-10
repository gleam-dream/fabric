# Record the status line as sent

<a id="adr-0044"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
Supersedes the points of [ADR 0033](0033-let-the-model-manage-its-view.md#adr-0033)
that the status line is never recorded and appears in the latest request only;
the line is still formatted by the application and still a user message of its
own.

Under ADR 0033 every request ends with a status line, and the next request
leaves it out. Each reply therefore answers a request whose last message the
model never sees again: its own history differs from what it was shown, and
the next request is a prefix of the one before only up to that line. A
provider that caches a repeated prefix by itself (OpenAI, Gemini) matches the
earlier request only up to the line, and the marks of ADR 0043 cannot cover it.

## Decision

- **The status line is a message of its own kind.** `model.Message` gains
  `StatusLine(text)`, the line a request ends with. `fabric/llm` sends it as a
  user message, as before.
- **The record keeps the line as sent.** A model reply carries the status
  line its request ended with, and the run's transcript stores it before the
  reply's assistant message. The record format is version 12. A formatter
  that prints nothing sends and records nothing. An attempt that ends with no
  reply records no line; the next attempt formats its own.
- **The view keeps the line with its exchange.** A line belongs to the
  exchange of the reply that answered it. A condensation of that exchange
  drops the line with it; an elision empties results and keeps the line. The
  line has no handle of its own, so no edit names it, and it counts toward the
  view's size. Without edits, each request is a prefix of the next, its line
  included.
- **Lines stay in the run that sent them.** The final view an earlier run
  returns (`fabric.generated_messages`, `fabric.handover_history`) leaves its
  status lines out, and input admission leaves any status line in imported
  history out, since another run's standing would mislead the model. The
  history codec carries the message like any other.
- **An older writer records no lines.** With a writer selected below version
  12, the controller sends the line unrecorded, as Fabric 0.9 did, so nothing
  is refused at a commit; the precedent is a handover under a writer below
  version 10.

Rejected: keeping the line out of the record and replaying it from the meter,
which cannot reproduce a line whose formatter or facts changed since; and
appending the line to the last result, which changes that result on the next
request (ADR 0033).

## Consequences

- Breaking: `model.Message` gains a variant, so a match over it without a
  catch-all stops compiling. The release is Fabric 0.10.0.
- The view grows by one line per turn until a condensation removes it, and a
  model's past lines stay before its past replies.
- A reader that knows only version 11 refuses every version 12 record, so
  stores keep writer 11 until every node reads version 12. A version 11 run
  recovered by version 12 has no past lines, and its view gains them only from
  its next reply on.
- Every request with a view changes from the second turn on, so the
  benchmark's view cassettes are recorded again.
