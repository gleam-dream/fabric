# A read's key is public

<a id="adr-0030"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
[ADR 0029](0029-a-run-reads-one-world.md#adr-0029) has a run answer a read
once per distinct question and compares two calls by the read's own input
codec: the arguments decoded, encoded again, every object's keys sorted. That
comparison lived in an internal module. An application that names what a run
read by the same question (a decision record that must find "the read of
order o-1" whatever spelling the model sent) had to rebuild it from
`tool.input_codec` and json_blueprint, with the sort written out a second
time, and could only check its copy against Fabric's behaviour.

## Decision

The comparison is public, and there is one implementation of it.

- **`tool.read_key(definition, arguments_json)`** is the text by which Fabric
  compares two calls of a read, from the arguments a call carries.
  `Error(Nil)` when the input codec does not decode them: such a call has no
  key, and Fabric refuses it before the policy.
- **`tool.read_key_of(definition, input)`** is the same text from a typed
  input. `Error(Nil)` when the input codec does not encode it.
  `read_key` is `read_key_of` applied to the decoded arguments.
- **One implementation.** `tool.read` gives the tool that function, on its
  input codec, as what the controller calls through the registry at each
  decision. The public functions call the same one with the definition's
  input codec. Nothing else sorts keys or compares arguments.
- **The guarantee.** For two calls of one tool bound with `tool.read`, with
  the codec the agent runs with: equal keys are calls the run treats as one
  read (a later one is recalled from an earlier success, identical ones of a
  turn share a body), and different keys are calls it runs apart. The rest
  of ADR 0029 still decides whether a result is recalled: the policy, a
  failure, a reconciliation, the scope of one run.
- **Both forms, because both are used.** A consumer names a read from the
  stored call when it derives a run's reads from its actions, and from a
  typed input when it looks one read up or answers a read from a record.
  With only the text form it would encode the input to JSON first, which
  the typed form does without a second decode.
- **The key is text, not a type.** It is canonical JSON of the arguments, so
  it is also arguments the input codec decodes to the same question, and a
  consumer stores it and compares it as a string. An opaque key type would
  stop a consumer storing or showing it without a second conversion, and
  would not stop two keys of different tools being compared, which the
  definition argument already makes explicit.

## What a key depends on

The input codec, and nothing else. A key computed with another version of a
tool's input codec names the question as that version read it, so a consumer
that stores keys across a codec change compares old keys with new ones at its
own risk, as a run's record does not: the run computes keys from its stored
calls with the deployed codec each time. The typed form agrees with the text
form for an input codec that decodes what it encodes; a codec whose encoding
its own decoder refuses has typed keys and no text keys.

## Rejected alternatives

- **Exposing the canonical encoding of any codec** (`canonical_json(codec,
value)`). It is json_blueprint's concern, and the promise here is narrower:
  the comparison Fabric's recall makes.
- **A key on `run.ActionRecord`.** A stored copy of the arguments that every
  reader must trust and every writer keep in step; ADR 0029 rejected it for
  the record, and the public function needs nothing stored.
- **A function on the bound `Tool`.** A consumer holds the definition, not
  the agent's bound tool, and a tool not bound with `read` has no key to
  give. The definition's key says how a read of it is compared; whether the
  agent bound it as a read is the application's own knowledge.

## Verification

`test/fabric/read_key_test.gleam`: one key for two spellings (key order at
two levels, spacing, `1` for `1.0`), and for a free-form object of 40 keys in
two orders, whose key is sorted; two keys for a reordered array and for
`null` against an absent field; no key for arguments the codec does not
decode; the typed form's key equals the text form's; a key keys to itself;
and, through real runs over every pair of those spellings, a run recalls the
second call from the first exactly when their keys are equal
(`equal_keys_are_what_a_run_recalls_test`). The controller's own tests
(`test/fabric/read_controller_test.gleam`) reach the same function through
the registry.

## Compatibility

Additive: two new functions in `fabric/tool`. No public type or signature
changes, and nothing stored changes.
