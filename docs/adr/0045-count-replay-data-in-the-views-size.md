# Count replay data in the view's size

<a id="adr-0045"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
The view's size estimate (ADR 0033) decides when Fabric elides overflowing
results and what the status line reports against the window. It skips the
provider replay data an assistant turn carries, though that data is sent back
on every request, and the provider counts it as input. Gemini attaches a thought signature, opaque
base64, to its turns, so a Gemini view is larger than its estimate, Fabric
elides too late, and the provider can reject a request the estimate said fits.

## Decision

- The estimate counts every assistant turn's replay data at about 0.4 tokens
  a byte, the rate measured from Gemini's billing of its thought signatures.
  The rate for text is unchanged.
- The estimate stays an estimate: handle sizes are fixed when content first
  appears, and the exchange size measured from provider reports, where built,
  replaces it.
- The benchmark's view window rises, to about 48k tokens, so that the view arm
  keeps room for its counted replay data, and its view cassettes are recorded
  again.

Rejected: a per-provider rate, which needs Fabric to know the provider behind
a model, and model metadata stays outside Fabric; and leaving the data out,
which keeps the window an undercount on Gemini.

## Consequences

- A Gemini view reads larger than in 0.9: overflow elision starts earlier,
  handle sizes of new exchanges grow, and the status line reports a fuller
  window. A view without replay data is unchanged.
- A run recovered across the upgrade can show different sizes on exchanges
  whose labels were computed before, which breaks its cached prefix once.
- On a provider whose replay data encodes more compactly, the estimate
  overcounts, and Fabric elides earlier than it needs to.

## Verification

- A turn with replay data is estimated larger than the same turn without it,
  by its replay bytes at the replay rate; a turn without replay data keeps its
  0.9 estimate.
- Overflow elision starts at a smaller count of exchanges when turns carry
  replay data.
- The benchmark's view arm, re-recorded at the raised window, completes
  without a request the provider rejects for its size.
