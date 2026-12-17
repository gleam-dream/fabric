# Erase a text from a finished family as a break-glass act

<a id="adr-0047"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
Amends [ADR 0033](0033-let-the-model-manage-its-view.md#adr-0033) and
[ADR 0028](0028-keep-each-model-reply-in-the-run-record.md#adr-0028): the
record of a finished run still never shrinks through its view, but one
deliberate act can now change the content it holds.

A run record keeps everything that reached the model: the original input,
every reply, every call's arguments and every result. Fabric writes it only
forward, and recall returns its exact bytes. Sometimes a person sends text
that must not be kept, such as someone else's personal data sent by mistake.
The application that holds the record then has to remove the text from every
copy, the run records included. Until now its only ways were to delete the
runs, which loses their evidence, or to edit the backend's JSON by hand. That
skips the revision check, races a live runner, and can leave the record
unreadable.

## Decision

- **Erasure is a break-glass act, named as one.** `fabric.break_glass_erase_stored(store, run, erasure)`
  is the only Fabric call that changes content a run has recorded, and
  `fabric.break_glass_erasure(text:, marker:)` makes its erasure. Its name
  says that it breaks the rule that records only grow, so no caller uses it
  as an ordinary write.
- **The application names an exact text and a marker.** Fabric replaces every
  occurrence of the text in the run's content with the marker. Content is
  what the model received or produced: original input, replies, status
  lines, call arguments, results, reconciliations, failure details, the
  answer and a handover's reason. Ids, tool names, usage and opaque provider replay data
  are not content and are never changed. Content that is JSON (call
  arguments, and a result or answer that holds JSON) is rewritten in its
  keys and string values, so the text matches whatever escaping the JSON
  used. An occurrence still in the stored string, as in a number or in a
  text result that only reads as JSON, is then replaced as text: removing
  the text outranks keeping such content valid JSON. A rewritten key that
  equals another key of its object is kept too, though a strict reader
  refuses the duplicate; refusing the erasure instead would keep the text. Content without the
  text keeps its exact bytes.
- **It reaches the whole family.** The run and every descendant are erased.
  A delegation passes its content to the child, so erasing only the parent
  would leave a copy.
- **It touches only finished, unheld runs.** Every run in the family must
  have ended, and none may have a runner, here or under a live lease. Each
  record is written by compare-and-set at its read revision and leaves the
  lease as it was read: a lease that a claim took since refuses the write,
  and a conflict or a refusal reads the run again. A graph run is refused: its state is application JSON
  whose meaning Fabric does not know.
- **It reports what it did and can be repeated.** The call returns how many
  occurrences it replaced. An erasure whose text is empty, or whose marker
  could form the text, alone or joined to the content beside it, cannot be
  made. An empty marker can only join a match's neighbours, so it is
  applied until no match is left. A repeat therefore replaces nothing. Records commit one by one,
  so an interrupted erasure is finished by calling it again.
- **The record keeps no note of the erasure.** The marker in the content is
  the only trace, and the application keeps its own audit of who erased
  what and why. A stored list of erasures would need a format version and
  would itself be a copy that names what was erased.

## Consequences

- A recall of erased content returns the marker, not the original bytes.
- An approval or reconciliation bound to a call whose arguments held the
  text now shows the marker. The run has ended, so no approval is waiting
  on it.
- Text the model paraphrased, or split across messages, is not found. Only
  exact occurrences are erased.
- A follow-on run that took the erased run's messages as input is another
  run, so the application erases it on its own, as it erases its own
  history storage.

## What it leaves out, and what brings it back

- **A callback over content.** It would let an application erase partial
  quotes, but Fabric could no longer say what changed, and a wrong callback
  could break a record. It returns if an application finds that exact text
  leaves copies it must erase.
- **Graph runs.** They return when an application needs to erase text from
  a graph's state, with a codec-aware erasure that the graph supplies.
- **A stored note of erasures.** It returns if an auditor needs Fabric's
  record, and not the application's, to show that it was erased.

## Rejected

- Deleting the affected runs. It loses all their evidence for one text, and
  pruning keeps families whole for a reason: a missing child blocks the
  whole family.
- Editing records in the backend. It skips the revision check, races
  runners, and misses the text where JSON escaped it.
