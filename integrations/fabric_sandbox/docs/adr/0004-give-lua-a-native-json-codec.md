# Give Lua a native JSON codec

<a id="adr-0004"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

## Context

Many reads answer JSON text rather than a JSON value: the benchmark's ledger
read returns each page as a string, and real tools often do the same. Such an
output reaches Lua as a string ([ADR 0003](0003-bind-the-runs-reads-into-lua.md)),
and Lua had no way to decode it. In a live benchmark run the model wrote a JSON
parser in Lua and ran it over the ledger's twelve pages, about 189 KB in all.
That took some 8 to 10 seconds of Luerl time, against the 10-second time bound,
so the recorded run replayed only on a fast enough machine: it timed out on CI
and passed locally. Any model that meets JSON text will spend its own tokens
writing a parser, and the evaluation's time running it.

## Decision

- Every evaluation, with or without reads, has a global `json` table:
  `json.decode(text)` returns the value JSON text holds, and
  `json.encode(value)` returns a value as JSON text. Both run natively, in
  Erlang, inside the evaluating process.
- They follow the one rule the reads' arguments and outputs already follow:
  an object is a table, an array a sequence from 1; a table with keys 1..n is
  an array, an empty table `{}`, any other table an object; a table with gaps,
  a key both as a number and as a string, a table that holds itself, a string
  that is not UTF-8, a function or a number that is not finite is not JSON.
  An encoded object's keys are sorted, so the same value gives the same text.
- JSON null is one value, `json.null`, present in every evaluation.
  `tools.null` is the same value, kept so that code written against the reads
  keeps working; `nil` and either name encode as `null`. One sentinel, under
  the name that does not depend on reads, keeps one rule for null whether or
  not the evaluation may call reads.
- A refusal raises a Lua error that names `json.decode` or `json.encode` and
  the reason; `pcall` catches it.
- A conversion is counted as running time and against the heap bound, as Lua
  code building the same values would be. `json.encode` can repeat one string
  many times, so it refuses a result longer than `lua.string_bytes` before
  building it, as `string.rep` does.
- `json` is a global beside `tools`, not a read, so the `lua` tool reserves no
  new read name; `all` and `null` stay reserved.
- The `lua` tool's description names `json.decode` and `json.encode` in one
  sentence, so a model uses them instead of writing a parser.

Rejected: a JSON library written in Lua and loaded by the prelude, which would
run at Luerl's speed and keep the replay machine-dependent; decoding a read's
string output automatically, which guesses at what a read meant by text; and a
second null sentinel for `json`, which would make `json.decode(text) ==
tools.null` false for the same JSON.

## Consequences

- Decoding the ledger's twelve pages and scanning every invoice takes about
  10 to 25 ms of the evaluation's time natively, against 8 to 10 seconds for
  the model's Lua parser.
- A decoded document costs Luerl heap as the same tables built in Lua would;
  the heap bound still applies.
- The `lua` tool's description changes, and so do the requests Fabric sends;
  recorded cassettes of the code arms are recorded again.
