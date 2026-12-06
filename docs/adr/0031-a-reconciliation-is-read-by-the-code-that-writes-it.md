# A reconciliation is read by the code that writes it

<a id="adr-0031"></a>

Proposed with the change that adds it; the pull request's merge accepts it. A
reconciled action holds one text, `run.Reconciled(content)`, which the model
received as the call's result. `tool.reconciliation` writes it for an output
or a definite failure, and `tool.unconfirmed_reconciliation` for a note that
nobody knows yet what happened. Nothing read it back. An application that
must know whether a reconciled read gave an answer (a decision record counts
an answer as a read and a failure as none) matched the shapes
`{"error": text}` and `{"unconfirmed": text}` itself, from the wording of the
two functions' documentation, with its own parse and its own bounds.

## Decision

`tool.reconciled(definition, content)` reads a reconciled action's content as
a `tool.Reconciliation(output)`:

- `Failed(message)` for what `reconciliation(definition, Error(message))`
  writes;
- `Unconfirmed(note)` for what `unconfirmed_reconciliation(note)` writes;
- `Answered(output)` for any other content the definition's output codec
  decodes;
- `Unreadable(content)` for everything else, with the content as recorded.

The rules behind it:

- **One place writes and reads the two forms.** The module that encodes a
  model-visible failure and an unconfirmed note names each form's member
  once, and its reader matches an object whose one member is that name and
  holds text. The writers and the reader cannot drift apart, and a round trip
  through them is the identity on the message.
- **The stored form does not change.** The reader accepts exactly what
  Fabric 0.8.0 and earlier wrote, so every reconciliation already recorded
  is read, and a node of an earlier release reads what this one writes.
- **No size bound.** A reconciliation is a person's content, which
  `max_result_bytes` does not bound, and the record's text is read as Fabric
  reads its own stored values (ADR 0020): without json_blueprint's default
  1 MiB limit. The two forms nest one level, so their parse admits one level
  and refuses a deeper document before building it; the output is then
  decoded without limits.
- **The forms are shapes, not bytes.** `fabric.reconcile` takes any text,
  and an operator may write `{"error": "declined"}` by hand, spaced as they
  like. The model reads it as the failure it is, so the reader does too.
- **The forms are read first.** A failure or a note is recognised whatever
  the tool's output codec is, so a reconciled failure recorded before a
  change to the output codec is still a failure.
- **What is neither is not guessed.** Content that is neither form and does
  not decode as the tool's output (an output recorded under an older codec,
  or a sentence a person typed) is `Unreadable(content)`. The caller decides
  what an unreadable reconciliation is to it; the model did receive it.

## The limit that remains

A tool whose own output encodes as `{"error": text}` or
`{"unconfirmed": text}` stores a reconciled output and a reconciled failure
(or note) as the same text. `reconciled` says `Failed` (or `Unconfirmed`)
for it, never `Answered`. The stored form cannot say which was meant, and
neither could the model, which received the same text either way; Fabric's
own failed calls (`ToolFailed`) hold that text too, for every tool. No
reading of today's stored form removes the ambiguity.

Removing it needs the kind stored beside the content: a `Reconciled` state
that carries whether it is an output, a failure or a note, written by
`fabric.reconcile` from a typed argument instead of a text. That changes
`run.ActionState`, the reconcile functions' signatures and the record, so it
is a breaking release with a stored-form change, and it would still read
every reconciliation recorded before it by today's rule. It is not decided
here.

## Rejected alternatives

- **Decoding with the output codec first.** A tool whose output is free-form
  JSON would then read every failure as an answer, and whether a failure is
  a failure would depend on the codec deployed when it is read.
- **Refusing to write an output shaped like a failure.**
  `tool.reconciliation` would need a new error for it, and the same output
  from the tool's body is recorded all the same.
- **`Result(output, String)` as the return.** It has no place for a note,
  and none for unreadable content that is not a failure.
- **A function on `run.ActionState`.** Only `Reconciled` holds such content,
  and the output's type comes from the definition; the caller matches the
  state and passes the content.

## Verification

`test/fabric/reconciled_test.gleam`: what `reconciliation` and
`unconfirmed_reconciliation` write reads back as written, for any text; the
literal bytes Fabric 0.8.0 stored are still written and are read; a failure,
a note and an output of 2 MiB are read; a hand-spaced form is read; an
object with a non-text member, a second member, another member name or a
nested value is an output of a free-form tool, not a failure; a tool whose
output is `{"error": text}` reads as `Failed`, with the two written texts
shown equal; content of an older output codec and free text are
`Unreadable` with the content; and the content a real run records for a
reconciled action is read as what it was reconciled with.

## Compatibility

Additive: one new type and one new function in `fabric/tool`. No existing
type or signature changes, and nothing stored changes.
