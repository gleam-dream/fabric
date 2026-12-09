# Send text tool output as text

<a id="adr-0038"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
Fabric encodes a tool's output with its codec and sends that JSON to the model.
An output whose codec encodes a string becomes a quoted JSON literal, so the
model received every quote escaped and every newline as `\n`. In the
model-managed view's prototype a page of JSON arrived as
`"{\"page\":1,...}"`, costing tokens and readability.

## Decision

When a tool's encoded output is a JSON string, the model receives the string's
text. Any other output is sent as its JSON. The record keeps the encoded JSON,
so replay, recovery and the record format are unchanged.

Rejected: a separate text tool constructor, which makes authors choose the
readable form every time; and leaving it, which keeps paying tokens for quoting
no model benefits from.

## Consequences

- A string output and the number or object it may spell reach the model
  identically; a tool that needs the distinction returns a structured output.
- Every existing tool with a string output changes what its model sees. Its
  record and handler do not change.
