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
text. Any other output is sent as its JSON. An empty string is sent as
`(empty)`, since a provider may refuse an empty tool result. The action's state
keeps the encoded JSON, so replay and recovery read the output the tool
returned and the record format is unchanged. The transcript holds what the
model receives, so the run's messages carry the text: the transcript of a
snapshot, `fabric.generated_messages` and `fabric.handover_history`. A record
written before this change keeps the JSON it was written with; nothing rewrites
a stored transcript.

Rejected: a separate text tool constructor, which makes authors choose the
readable form every time; and leaving it, which keeps paying tokens for quoting
no model benefits from.

## Consequences

- On Anthropic and OpenAI, a string output and the number or object it may
  spell reach the model as the same text; a tool that needs the distinction
  returns a structured output. Google's function responses are JSON objects,
  and llm_wire sends any result text that spells a JSON object as that object,
  so on Gemini a string output that spells an object reaches the model as
  structured data, not as text; any other text arrives wrapped as
  `{"output": text}`.
- Every existing tool with a string output changes what its model sees, and
  the transcript and the messages a follow-on run continues from change with
  it. Its action state and handler do not change.
