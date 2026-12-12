# Fabric retained measurements

Fabric has no runtime benchmark or load harness. The only measurements it
retains are dated live-provider observations, taken by explicit commands that
the gate never runs. They are observational: no threshold depends on them and
none is a performance claim.

This is one of two retained references. [ORACLE.md](ORACLE.md) records what is
compared against upstream behavior. The design states the rules in its
[verification section](design/design.typ#verification-and-extension-obligations),
[ADR 0017](adr/0017-retain-live-provider-evidence-as-dated-sanitized-captures.md)
records the decision to retain these captures, and
[AGENTS.md](../AGENTS.md#references) lists both references.

## Scope

- **Decision adapters** (`consumers/decision`): one OpenAI structured-output
  request and one TypeSafe classification request, each with a 20-second deadline.
- **Paired review** (`consumers/writing`): the frozen twelve-case corpus
  ([`fixtures/cases.json`](../consumers/writing/fixtures/cases.json)) through each
  reviewer. Each case supplies source text, a brief and a draft; the reviewer
  chooses approve, revise or reject with its native provider protocol.
- **Model-managed view** (`bench/`): four tool tasks with automatic answer
  checks, each run with the full transcript, application compaction, the
  view and the view with code that calls the reads; see
  [its section](#model-managed-view-comparison) and the latest results,
  [the five arms with cost](#five-arms-with-cost).
- **Refund desk** (`bench/`): a desk that issues refunds and flags accounts
  from a workspace of files, in Fabric's arms and in a Claude Code session;
  see [Fabric against Claude Code](#refund-desk-fabric-against-claude-code).

## Method

- Each reviewer ran each case once, alternating reviewer order, without retries
  or failed-case exclusions. Expected labels and rationales are never sent to a
  provider.
- Monotonic time covers graph start through the recorded decision, including
  adapter, network and graph overhead. Each sample used a fresh VM and
  connection; generation, compilation and VM startup are excluded.
- Failures are retained, not retried. Billing is left unknown.

## Run

Live commands make real requests. Put `OPENAI_API_KEY` and `TYPESAFE_API_KEY` in
the environment or the ignored root `.env.local`; the script reads only those
names (and optional `FABRIC_DECISION_MODEL` and `FABRIC_CLASSIFIER_MODEL`) as
data. The output directory must be new.

```sh
# the decision adapters, one request each
nix develop -c sh -c 'cd consumers/decision && gleam run'
nix develop -c sh -c 'cd consumers/decision && gleam run -m fabric_decision_classifier'

# the paired review comparison: 24 requests
nix develop -c python3 consumers/writing/run_live.py \
  --live --mode compare --output /tmp/fabric-writing-timing
```

A rerun can resolve different provider versions, so it is a new measurement and
not a recreation of the historical environment.

## Retained results

Taken on 30 September 2026. Raw data: [`evidence/writing-20260930.json`](evidence/writing-20260930.json)
(all 24 measurements, provider receipts and source-file SHA-256 values; corpus
SHA-256 `1ad083bdb7a6dd4898de7b4e6577c8e40023aefd4c90dada21977b58be18a207`) and
[`evidence/live-adapters-2026-09-30.txt`](evidence/live-adapters-2026-09-30.txt).

| Reviewer                                                     | Samples |     Median | Minimum–maximum |
| ------------------------------------------------------------ | ------: | ---------: | --------------: |
| GPT-4.1 nano (`gpt-4.1-nano-2025-04-14`)                     |      12 | 2,698.5 ms |  1,110–4,576 ms |
| TypeSafe Jev (requested `jev-latest`, resolved `jev-1.13.0`) |      12 |     465 ms |      425–506 ms |

Both decision entry points also completed on that date and selected `publish`
for a synthetic statement; the capture keeps the observed values and usage.

## Limits

- These are historical observations. They establish neither current latency,
  Fabric-only overhead nor production throughput.
- Runtime versions and hardware were not recorded, and the LLM receipt records
  only the requested model, not its resolved revision.
- Typed decisions and label matches are not performance measurements. Review
  quality is judged separately in
  [ADR 0012](adr/0012-keep-review-producers-interchangeable.md); the original
  comparison is retrievable at Fabric revision
  `ab678abe3b49b2d8dedc8b63845c35a60e6f918f`.

## Model-managed view comparison

[ADR 0039](adr/0039-keep-the-benchmark-beside-the-code.md) keeps this
benchmark in `bench/`, a nested project the gate compiles. The gate runs its
scripted runs and replays one recorded live view run per task, offline; the
live runs below are explicit commands.

### Method

- **Tasks** (`bench/src/fabric_bench/task.gleam`), each with generated data and
  an automatic answer check:
  - `lookup`: two short calls, no context pressure; the overhead check.
  - `ledger`: twelve ledger pages of about 4k tokens each; find every invoice
    approved by its requester.
  - `logs`: eighteen log pages (three services, six hours); find the one trace
    with an ERROR in every service.
  - `sales`: a 3,000-row workspace file summarised with the sandbox's `lua`
    tool; the file never enters the transcript.
  - `refunds` and `refunds_large`: the refund desk below, graded on its
    writes rather than an answer.
- **Arms** (`bench/src/fabric_bench/arm.gleam`), all with one model window:
  - `full`: the whole transcript; a request over the window ends the run as a
    provider refusal would.
  - `compact`: application compaction outside Fabric; at 90% of the window
    the oldest tool results are cleared until the request is under half of it.
    The model takes no part.
  - `view`: Fabric's model-managed view (`agent.with_view`) with a status line
    of turn, view size and token totals.
  - `code`: the view, with the sandbox's `lua` tool, whose code may call the
    task's reads (`tool.call_reads`); the model may call them too
    (`tool.Both`).
  - `code_only`: the same, but only code calls the reads (`tool.Code`): they
    are not declared to the model.

  The task's application tools are reads (`tool.read`). In `full`, `compact`
  and `view` only the model calls them (`tool.Direct`), so `view`, `code` and
  `code_only` compare who calls a read. The gate replays a recorded `view`, `code` and
  `code_only` run of each task, and fails when a cassette is missing.

- Sizes are estimated as the view estimates them, a quarter of a token per
  byte, system prompt and tool declarations included. Token totals are the
  provider's reports. Each run is one row of JSON Lines: success, outcome,
  turns, input and output tokens, the largest request (`max_view`), the whole
  transcript, view tool calls, model time and the answer.
- Each row also has the input read from and written to the provider's cache
  (`cache_read_tokens`, `cache_write_tokens`, 0 where none was reported) and
  `cost_usd`: what the run's tokens cost at the benchmark's dated price table
  (`bench/src/fabric_bench/price.gleam`), cached input at its own rate, or
  `null` for a model the table does not price. After the runs, each arm's
  total cost is printed. Fabric itself has no prices. Only a model the table
  prices gets a cost; any other, `gpt-5.1` and `claude-sonnet-5-5` included,
  reports `cost_usd: null`. Each entry names the vendor page its figures come
  from and the day they were read: `gemini-4-neon` is $3.00 input, $0.15
  cached input (implicit caching only) and $15.00 output, thinking included,
  per million tokens on the Standard paid tier, read from
  [Google's pricing page](https://ai.google.dev/gemini-api/docs/pricing) on
  9 December 2026.
- Failures are kept, not retried.

### Refund desk method

[ADR 0046](adr/0046-benchmark-a-refund-desk-against-claude-code.md) adds a task
whose work has effects. No results are retained yet.

- **Workspace.** `bench/src/fabric_bench/refunds/workspace.gleam` generates it
  from a seed, the same on every machine, at two sizes: `small` (60 orders,
  seed 46, about 25.6k tokens of evidence) and `large` (600 orders, seed 460,
  about 251k), measured as the view estimates, a quarter of a token per byte.
  The output is committed under `bench/data/refunds/<size>/`: the workspace
  in `workspace/` and the answer key beside it in `answer-key.json`, so a
  copy of the workspace never holds the key. `cd bench && gleam run -m
fabric_bench/refunds/regenerate` writes both sizes again, and a test fails
  when the committed files differ from the generator's.

  ```text
  workspace/
    policy.md              the refund rules; over 100.00 needs approval
    orders/page-NN.json    ten orders a page, one per line, with lines,
                           shipping and the customer's request or null
    payments/YYYY-MM.csv   the processor's captures, with their status
    refunds.csv            refunds already issued
    ledger/page-NN.md      the journal, with the risk team's RISK notes
  answer-key.json          expected refunds, accounts to flag, cases
  ```

  Eleven trap templates, each with several wordings, fill a thirtieth of the
  orders each: a damaged item (always over 100.00), a double charge, a
  refund already issued, a partial shipment, a currency mismatch, an open
  chargeback, a fraud signal to flag, a near-duplicate charge, a request out
  of time, a late express delivery and a change of mind. The rest are
  background orders, delivered whole and on time.

- **Reads.** `full`, `compact` and `view` read the files with `list_files`
  and `read_file`, reads only the model calls. `code` and `code_only` read
  the same files with the sandbox's `lua` tool.
- **Writes.** `issue_refund(order, amount_cents)` and
  `flag_account(account, reason)` are tools only the model calls, in every
  arm, bound with `tool.bind`. They write to a ledger outside the run that
  keys each write by its action. The policy requires approval for a refund
  over 10000 cents; an oracle reviewer approves a refund whose order and
  amount are in the answer key, once per order, and rejects any other, and
  the model sees the rejection.
- **Grade.** `bench/src/fabric_bench/refunds/grade.gleam` scores the write
  log, one JSON object a line:

  ```text
  {"tool":"issue_refund","order":"O-10012","amount_cents":12999,"outcome":"applied"}
  {"tool":"issue_refund","order":"O-10031","amount_cents":4500,"outcome":"rejected"}
  {"tool":"flag_account","account":"A-4127","reason":"card testing","outcome":"applied"}
  ```

  Other members are ignored (Fabric's log adds `request`, the action that
  made the write). A row of the task adds `refunds_correct`,
  `refunds_wrong`, `refunds_missed`, `refunds_duplicate`, `rejected`,
  `flags_right`, `flags_wrong`, `flags_missed` and `write_problems`, each
  `null` for a task with an answer. A run succeeds when it applied every
  expected refund once, applied no other and flagged exactly the expected
  accounts, however the run ended.

- **Claude Code.** `dev/bench-claude-code` runs the same task as a headless
  `claude -p` session in a copy of the workspace without the answer key, in
  a fresh directory outside any repository. The session reads with Read
  and Glob, the counterparts of `read_file` and `list_files`, and with
  `--reads code` (arm `claude_code`) also Bash, where it can run programs as
  the code arms do; `--reads files` (arm `claude_code_files`) has no Bash, to
  set beside the arms without code. No Grep: Fabric's arms have no search
  tool. `--window` sets the CLI's `--autocompact` window (100000, its least)
  to match Fabric's `--window`. It writes through `fabric_bench/refunds/mcp`, a stdio
  MCP server built on Relay with the same two tools, descriptions, approval
  rule and oracle reviewer; its results read as the desk's (a receipt, or
  the rejection Fabric shows, as a tool error) and it appends every request
  to the same write log. A gate test drives the server over stdio and
  checks that it decides as the Fabric policy does on the same requests.
  The session runs with no user or project settings, memory, CLAUDE.md,
  hooks or other MCP servers (`--restricted`,
  `--setting-sources ""`, `--strict-mcp-config` and an empty
  `CLAUDE_CONFIG_DIR`), in `dontAsk` mode with only those tools allowed,
  `--max-turns 80` and the spend left under the cap as `--max-budget-usd`.
  Bash's subprocesses start without credential variables
  (`CLAUDE_CODE_SUBPROCESS_ENV_SCRUB`).
  It signs in with the Claude subscription through `CLAUDE_CODE_OAUTH_TOKEN`
  (from `claude setup-token`), with `ANTHROPIC_API_KEY` removed from its
  environment: the API refused promotional credit for Claude Code's requests,
  and `--bare`, which reads only the API key, also drops Glob and Grep. Its
  `cost_usd` is the CLI's API-equivalent figure, not a charge, and prices
  cache writes at the one-hour rate, 2x input, where the bench's table
  uses the five-minute 1.25x.
- **Keeping the key out of reach.** The server reads a copy of the key under
  a neutral name in a sibling of the workspace with a random name, which
  also holds the MCP config, the settings, the write log and the stream;
  nothing in the workspace names it. The CLI's config directory is a third
  sibling with its own random name, because the CLI tells the session a path
  in it when it saves a tool output too long to show. Read and Glob stay in the working
  directory (`--restricted`). Bash, allowed so the session can script as the
  code arms do, runs in the CLI's sandbox, set through `--settings`: no
  network, no unsandboxed escape, no reads of the run's directory but the
  workspace, of the repository or of the home directory, and no Bash at all
  where the sandbox cannot start. Every run keeps its
  `--output-format stream-json --verbose` stream, and the row's
  `leak_suspect` is `true` when a tool input names a path outside the
  workspace, the config directory and the session's own `$TMPDIR`, a parent or home directory, the key's directory, the sibling,
  the repository, `answer-key`, `bench/data` or `mcp.json`; `leak_inputs`
  lists them. A suspect is a run to read, not a proven leak.
- **Claude Code's row.** The runner's columns with the arm `claude_code`,
  from the stream's final `result` event: `turns` (`num_turns`, which
  counts tool calls, not model requests as Fabric's `turns` does), tokens,
  cache reads and writes summed over `modelUsage`, `cost_usd`
  (`total_cost_usd`), `model_ms` (`duration_api_ms`) and `wall_ms`
  (`duration_ms`). The window and view columns are `null`; `cli_version`,
  `leak_suspect` and `leak_inputs` are added.
- **Recovery.** A gate test stops the runner at each of the small desk's
  twelve writes in turn, once with the write reaching the ledger and once
  with it lost on the way. Recovery makes the running write an uncertain
  effect, the desk reconciles it from the ledger by its action, and the
  ledger ends with each write once.
- **Price.** `claude-haiku-5-5` is $0.10 input and $0.50 output per million
  tokens for a prompt up to 100k tokens and five times that above it, with
  cache reads at 0.1 and five-minute cache writes at 1.25 times the input
  rate of the request's tier. Every run is now priced reply by reply, each
  at its own prompt's tier; a run whose record lost replies has no cost.

### Run

Live runs spend provider tokens. Keys come from the environment only
(`GEMINI_API_KEY`, `OPENAI_API_KEY` or `ANTHROPIC_API_KEY`); the scripts read
no file for them, so load your own first. Each `dev/bench-live` run writes a
new dated file under `bench/results/`; `dev/bench-claude-code` appends its row
to a dated file there.

```sh
set -a; . ~/.env; set +a
# the comparison: four tasks, five arms, three rounds on Gemini
nix develop -c dev/bench-live --rounds 3 --gap-ms 4000
# re-record the cassettes the replay tests use: one view, one code and one
# code_only run per task
nix develop -c dev/bench-live --record --gap-ms 4000
# or only some arms, among view, code and code_only
nix develop -c dev/bench-live --record --arms code_only --gap-ms 4000
# the refund desk at both sizes (no cassettes are recorded for it yet)
nix develop -c dev/bench-live --tasks refunds,refunds_large --provider anthropic --model claude-haiku-5-5
# a Claude Code session on the refund desk: refuses to start once --spent
# reaches --spend-cap, so the cap can count the Fabric runs' spend too
nix develop -c dev/bench-claude-code --size small --spend-cap 10 --spent 0
# record on Anthropic, with a cap on what the runs may spend in US dollars
nix develop -c dev/bench-live --provider anthropic --record --spend-cap 3 --gap-ms 1000
```

`--spend-cap` prices each reply at the bench's price table as it arrives
and refuses the next model call, unsent, once the total reaches the cap; the
run whose call is refused fails, so its cassette is not replaced.
Anthropic cassettes go to `bench/test/cassettes/anthropic/`.

`--gap-ms` paces model calls for a provider's request rate. Recording writes
`bench/test/cassettes/<task>.json` for the view arm and
`<task>-<arm>.json` for a code arm, and replaces a cassette only when the run's answer passes the task's
check; a failed run leaves the cassette as it was and keeps its exchanges beside it as `<cassette>.failed`, which git ignores, so a request the provider refused can be read. HTTP Gun's redaction drops
credential headers and query parameters such as `key`, and replaces request
fields with credential-like names; the bench's requests carry none (the `lua`
tool's input is `source`, not `code`), so a replay compares every request
body whole, the model's Lua included. Responses are stored as received. The
script refuses a cassette that names a credential header or holds the key's
value, which it compares without printing it. A change to the requests Fabric
sends fails the replay tests until the cassettes are recorded again. `nix develop -c sh -c 'cd bench && gleam run'` runs the
scripted model offline.

### Retained results

Taken on 8 December 2026 with the prototype harness that preceded `bench/`, on
Gemini (`gemini-4-neon`), a 24k-token window and three rounds per task and arm.
Raw data:
[`bench/results/2026-12-08-gemini-4-neon-prototype.jsonl`](../bench/results/2026-12-08-gemini-4-neon-prototype.jsonl).
Input tokens are the mean over the three rounds.

| Task   | Full         | Compact      | View          |
| ------ | ------------ | ------------ | ------------- |
| lookup | 3/3, 633 in  | 3/3, 836 in  | 3/3, 1,540 in |
| ledger | 0/3 (window) | 3/3, 239k in | 3/3, 96k in   |
| logs   | 1/3          | 3/3, 414k in | 3/3, 146k in  |
| sales  | not run      | not run      | 3/3, 3,703 in |

The prototype differed from `bench/`: it built its own view and status line
over Fabric's model port, showed tool results unquoted, and its status line
reported elapsed time. Its tasks, answer checks and arms are the ones `bench/`
ports.

On 9 December 2026, `dev/bench-live --record --gap-ms 4000` recorded one view
run per task with `bench/` itself, on the same model and window; these runs are
the cassettes the replay tests use. They were recorded again the same day
after the status line became a message of its own after the view, Fabric's
elisions began to persist and view edits began to be settled without a task;
the sales cassette was recorded once more after the `lua` tool's input field
was renamed from `code`, which the redaction had replaced, to `source`.
Raw data:
[`bench/results/2026-12-09-gemini-4-neon-recording.jsonl`](../bench/results/2026-12-09-gemini-4-neon-recording.jsonl).

| Task   | Success | Turns | Input tokens | Output tokens | Largest request | Transcript |
| ------ | ------- | ----: | -----------: | ------------: | --------------: | ---------: |
| lookup | yes     |     2 |        1,845 |           340 |             704 |         83 |
| ledger | yes     |     6 |      102,012 |         8,890 |          13,021 |     47,634 |
| logs   | yes     |     7 |      154,832 |        13,067 |          16,199 |     46,524 |
| sales  | yes     |     2 |        2,732 |           703 |           1,273 |        563 |

One round per task: these runs confirm that the ported benchmark reproduces
the prototype's view results, and that Gemini accepts the status line as a
user message of its own after a turn's function responses, and nothing more.

On 10 December 2026, after each reply began to record the status line it
answered ([ADR 0044](adr/0044-record-the-status-line-as-sent.md)) and the
view's size began to count provider replay data
([ADR 0045](adr/0045-count-replay-data-in-the-views-size.md)),
`dev/bench-live --record --gap-ms 4000` recorded every cassette again at the
new default window of 48k tokens, which leaves room for the thought
signatures Gemini's turns carry. All twelve runs passed their checks, none
was refused for its size, and Fabric elided nothing for the window. The
recording cost $1.16 at the price table: $0.94 for the view arm, $0.11 for
each code arm. Raw data:
[`bench/results/2026-12-10-gemini-4-neon-recording-48k.jsonl`](../bench/results/2026-12-10-gemini-4-neon-recording-48k.jsonl).
The view arm, against the cassettes it replaced (24k window, status line
unrecorded); input counts cached input, output counts thoughts:

| Task   | Turns | Input tokens      | Cached         | Output tokens   | View edits by the model                      |
| ------ | ----- | ----------------- | -------------- | --------------- | -------------------------------------------- |
| lookup | 2 → 2 | 1,834 → 1,870     | 0 → 0          | 432 → 448       | none → none                                  |
| ledger | 6 → 5 | 98,063 → 114,486  | 1,342 → 28,417 | 7,448 → 7,656   | 4 elisions, 4 notes → 1 elision, 2 condenses |
| logs   | 7 → 7 | 144,969 → 142,242 | 2,720 → 36,335 | 18,412 → 13,771 | 1 elision, 5 notes → 3 condenses             |
| sales  | 3 → 2 | 4,807 → 3,033     | 0 → 0          | 911 → 967       | none → none                                  |

One round each, so the change in what the model chose to edit says little.
The cached share of the long tasks rose from about 2% to about a quarter,
which fits each request now repeating the one before it whole until an edit;
one round cannot separate that from the wider window and the fewer edits.

### Comparison of the three arms

Taken on 9 December 2026 with `bench/` at the top of the 0.9 stack, after the
second review's fixes, by
`dev/bench-live --model gemini-4-neon --rounds 3 --gap-ms 4000`: four tasks,
three arms, three rounds, a 24k-token window. Raw data:
[`bench/results/2026-12-09-gemini-4-neon-comparison.jsonl`](../bench/results/2026-12-09-gemini-4-neon-comparison.jsonl).
Input tokens are the mean over the three rounds, with the range for the long
tasks.

| Task   | Full                         | Compact                  | View                     |
| ------ | ---------------------------- | ------------------------ | ------------------------ |
| lookup | 3/3, 636 in                  | 3/3, 628 in              | 3/3, 2,176 in            |
| ledger | 0/3 (window)                 | 3/3, 180k in (114k–273k) | 3/3, 101k in (100k–101k) |
| logs   | 0/3 (window 2, output limit) | 3/3, 459k in (307k–586k) | 3/3, 129k in (116k–140k) |
| sales  | 3/3, 2,166 in                | 3/3, 2,854 in            | 3/3, 4,208 in            |

- Under pressure the view finished every run, with 7 to 10 edits per run and
  its largest request at 11k to 13k tokens. The full transcript passed the
  window on every long-task run but one, which reached its output limit.
- Against application compaction the view used 44% fewer input tokens on
  `ledger` and 72% fewer on `logs`, in fewer turns and with a much narrower
  spread. Freehand measured 7 to 19 percent in cost for its own compaction
  preset; this compaction arm is cruder (it clears results, it does not
  summarise) and these are input tokens, not cost, so the two are not
  comparable.
- Without pressure the view costs about 1,500 more input tokens a run, its
  tool declarations and status line.
- Cached input was not counted, so billing, where a stable prefix matters, is
  unmeasured. No harness outside Fabric was run.

### Five arms, with cost

Taken on 9 December 2026 with `bench/` at the top of the 0.9 stack, once
cached input was counted and runs were priced, by
`nix develop -c dev/bench-live --model gemini-4-neon --rounds 3 --gap-ms 4000 --out bench/results/2026-12-09-gemini-4-neon-five-arms.jsonl`:
four tasks, five arms, three rounds, a 24k-token window, 60 runs. Raw data:
[`bench/results/2026-12-09-gemini-4-neon-five-arms.jsonl`](../bench/results/2026-12-09-gemini-4-neon-five-arms.jsonl).
Each row gives the successes, then the mean over the three rounds of input
tokens (with the range for the long tasks), the input read from Gemini's
cache (with its share of the input), turns and cost per run in US dollars.

| Task   | Arm         | Success      | Input tokens     | Cached      | Turns |   Cost |
| ------ | ----------- | ------------ | ---------------- | ----------- | ----: | -----: |
| lookup | `full`      | 3/3          | 652              | 0           |   2.0 | 0.0077 |
| lookup | `compact`   | 3/3          | 635              | 0           |   2.0 | 0.0071 |
| lookup | `view`      | 3/3          | 1,759            | 0           |   2.0 | 0.0112 |
| lookup | `code`      | 3/3          | 2,832            | 0           |   2.0 | 0.0174 |
| lookup | `code_only` | 3/3          | 2,439            | 0           |   2.0 | 0.0129 |
| ledger | `full`      | 0/3 (window) | 146k (122k–159k) | 101k (69%)  |   7.3 | 0.2087 |
| ledger | `compact`   | 3/3          | 264k (256k–273k) | 66k (25%)   |  12.7 | 0.7080 |
| ledger | `view`      | 3/3          | 99k (96k–100k)   | 1.3k (1.4%) |   6.0 | 0.4030 |
| ledger | `code`      | 3/3          | 14k (7.4k–21k)   | 3.6k (26%)  |   4.0 | 0.0838 |
| ledger | `code_only` | 3/3          | 9.4k (7.5k–13k)  | 1.3k (14%)  |   3.3 | 0.0734 |
| logs   | `full`      | 0/3 (window) | 230k (191k–259k) | 175k (76%)  |   8.7 | 0.3736 |
| logs   | `compact`   | 3/3          | 386k (41k–599k)  | 103k (27%)  |  12.3 | 1.1063 |
| logs   | `view`      | 3/3          | 140k (138k–143k) | 2.5k (1.8%) |   6.7 | 0.6814 |
| logs   | `code`      | 3/3          | 3.6k (3.5k–3.8k) | 0           |   2.0 | 0.0283 |
| logs   | `code_only` | 3/3          | 6.2k (5.7k–7.1k) | 329 (5.3%)  |   3.0 | 0.0371 |
| sales  | `full`      | 3/3          | 2,782            | 0           |   2.7 | 0.0224 |
| sales  | `compact`   | 3/3          | 2,710            | 0           |   2.7 | 0.0213 |
| sales  | `view`      | 3/3          | 2,911            | 0           |   2.0 | 0.0224 |
| sales  | `code`      | 3/3          | 2,754            | 0           |   2.0 | 0.0192 |
| sales  | `code_only` | 3/3          | 4,360            | 0           |   2.7 | 0.0293 |

Total cost over each arm's 12 runs: `full` $1.84 (its six failed runs
included), `compact` $5.53, `view` $3.35, `code` $0.45, `code_only` $0.46.

- Code that calls the reads cuts the long tasks' cost against the view by
  about 5 times on `ledger` ($0.08 and $0.07 a run against $0.40) and 18 to
  24 times on `logs` ($0.03 and $0.04 against $0.68), in fewer turns, and
  both code arms finished all six long-task runs. The pages stay in the
  sandbox; only what the code returns reaches the model. The full
  transcript passed the window on every long-task run.
- The view costs 43% less than application compaction on `ledger` and 38%
  less on `logs`, though it sends 63% and 64% fewer input tokens. Compact
  gets about a quarter of its input from Gemini's implicit cache, at a
  twentieth of the price, while the view gets 1 to 2%.
- The view's cache hit rate is near zero: on `ledger` the full transcript
  read 69% of its input from the cache, the view 1.4%. Its elisions and
  condensations rewrite earlier messages, which breaks the cached prefix from
  the first edit on. Keeping that prefix stable is an optimisation target,
  not yet built.
- The short tasks cost under 3 cents a run in every arm. The view and code
  arms send their tool declarations and status line, about 1k to 2k more
  input tokens on `lookup`, which no cache absorbs at this size.

Caveats: three rounds, one model and one day. Costs come from the dated price
table in `bench/src/fabric_bench/price.gleam`, read from Google's pricing page
on 9 December 2026, and change with it. The cached share depends on Gemini's
implicit caching, which the benchmark does not control; another provider, or
explicit caching, would change the compact and full arms most. The rows
predate the `unreported_replies` column, so they do not say whether every
reply reported usage; a reply without usage would make its run's cost low.

### Anthropic, with prompt caching

On 10 December 2026, `dev/bench-live --provider anthropic --record` recorded
the view, code and code_only arms on `claude-sonnet-5-5`, one run per task
and arm, cheapest expected first, under a $3 spend cap, with Fabric's
default five-minute prompt cache: the first requests to reach Anthropic
with Fabric's cache marks. The view arm's logs run was left out for cost.
Prices are the bench's table: $2/M input, $10/M output, $0.10/M cache read
and $2.50/M five-minute cache write. Raw data:
[`bench/results/2026-12-10-claude-sonnet-5-5-recording.jsonl`](../bench/results/2026-12-10-claude-sonnet-5-5-recording.jsonl).

Later that day the view arm's ledger and sales runs, and the code arms'
ledger, logs and sales code_only runs, were recorded again on llm_wire
0.5.1: its replay data for a thinking turn is larger, and Fabric counts
replay data in the view's size labels, so the earlier cassettes of runs that
sent a thinking turn back no longer replayed. The ledger run's first recording was refused at the third request with HTTP 400:
the model had elided a page its thinking had read, and Anthropic binds a
thinking block to the content before it. llm_wire 0.5.1 sends such a turn
without its thinking. Every run passed its check, and its cassette replays
in the gate.

| Arm       | Task   | Success | Turns |   Input | Cache write | Cache read | Output |    Cost | Uncached | Input cost ratio |
| --------- | ------ | ------- | ----: | ------: | ----------: | ---------: | -----: | ------: | -------: | ---------------: |
| view      | lookup | yes     |     2 |   2,886 |       1,488 |      1,214 |     85 | $0.0051 |  $0.0066 |             0.73 |
| view      | ledger | yes     |    13 | 147,852 |     123,640 |     23,530 |  2,880 | $0.3416 |  $0.3245 |             1.06 |
| view      | sales  | yes     |     3 |   6,710 |       2,731 |      3,698 |    804 | $0.0158 |  $0.0215 |             0.58 |
| code      | lookup | yes     |     2 |   4,148 |       2,118 |      1,842 |     86 | $0.0067 |  $0.0092 |             0.71 |
| code      | ledger | yes     |     4 |  34,163 |      11,153 |     22,698 |    759 | $0.0384 |  $0.0759 |             0.45 |
| code      | logs   | yes     |     2 |   4,971 |       2,901 |      1,806 |    471 | $0.0127 |  $0.0147 |             0.80 |
| code      | sales  | yes     |     2 |   3,958 |         730 |      2,988 |    571 | $0.0083 |  $0.0136 |             0.33 |
| code_only | lookup | yes     |     2 |   3,864 |       2,003 |      1,675 |     95 | $0.0065 |  $0.0087 |             0.72 |
| code_only | ledger | yes     |     4 |  11,722 |       3,647 |      7,759 |    622 | $0.0167 |  $0.0297 |             0.45 |
| code_only | logs   | yes     |     3 |   7,203 |       2,791 |      4,107 |    379 | $0.0118 |  $0.0182 |             0.56 |
| code_only | sales  | yes     |     2 |   3,930 |       2,196 |      1,494 |    473 | $0.0108 |  $0.0126 |             0.78 |

Input counts every input token, cached ones included. Uncached is the same
run's tokens with all input at $2/M. The input cost ratio is the run's input
cost against that uncached input cost. Over each arm, input cost came to
1.03 of uncached in the view arm, 0.50 in code and 0.56 in code_only. The
design estimated 0.91, 0.45 and 0.62. On Anthropic a view edit rewrites the
cache: an elided or condensed message changes the prefix from that point,
so the next request writes everything after it again at 1.25x. That is why
cache writes dominate the view arm's ledger run, where 22 view calls over
13 turns wrote 123,640 tokens and read 23,530. On Anthropic the view
arm's input cost came out at 1.03 of uncached: its cache writes after view
edits outweighed its cache reads, so caching did not pay for this
view-heavy recording. All runs but that one are short, two to four
turns, so the 1.25x write of the first request weighs more than in a long
run, and one round says little about any one figure. The recorded runs
cost $0.474, against $0.535 with all input uncached.

### Refund desk: Fabric against Claude Code

On 12 December 2026 the refund desk ([its method](#refund-desk-method)) ran
on `claude-haiku-5-5` in Fabric's arms and in a headless Claude Code 2.1.304
session, three rounds per task, arm and session, to separate two effects:
running code over the evidence, and the harness around the model. Both
sides read the same workspace through tools that match: Fabric's
`list_files` and `read_file`, Claude Code's Glob and Read, with no search
tool on either side. A code arm also runs programs: Fabric's Lua in the
sandbox, which may call only those two reads, and Claude Code's Bash, where
the model wrote Python with the whole Unix toolset. Both write through the
same desk, receipts, approval rule and oracle reviewer, under the same
prompt and a 100k-token window: `--window 100000` for Fabric,
`--autocompact 100000` (the CLI's least) for Claude Code. Fabric stops at 80
model requests; Claude Code ran with `--max-turns 80`, and no run of it made
more than 20 model requests.

Fabric ran on the API key. Claude Code ran on a Claude subscription: the
API refused promotional credit for Claude Code's requests, and its
`cost_usd` is the CLI's figure for the same tokens at API prices, not a
charge. Costs below are the bench's table for both sides: $0.10/M input,
$0.50/M output, cache reads at 0.1x and five-minute cache writes at 1.25x,
all five times higher in a request over 100k tokens. The CLI's own figure
prices cache writes at 2x, the one-hour rate: $0.088 and $0.036 for the two
large Claude Code arms below.

Claude Code's `num_turns` counts tool calls. The requests below count model
requests on both sides: Fabric's `turns`, and the distinct assistant message
ids in each Claude Code run's kept stream.

Commands:

```sh
dev/bench-live --provider anthropic --model claude-haiku-5-5 --tasks refunds,refunds_large --arms view,compact,code_only --window 100000 --spend-cap 2
dev/bench-claude-code --size small --reads files --window 100000 --spend-cap 10   # and --reads code, and --size large
dev/bench-live --provider anthropic --model claude-haiku-5-5 --tasks refunds_large --arms code_only --window 100000 --rounds 3 --raise-limits --spend-cap 0.5
```

Raw data:
[`2026-12-12-claude-haiku-5-5-refunds-fair.jsonl`](../bench/results/2026-12-12-claude-haiku-5-5-refunds-fair.jsonl)
with its rounds
[two](../bench/results/2026-12-12-claude-haiku-5-5-refunds-fair-r2.jsonl) and
[three](../bench/results/2026-12-12-claude-haiku-5-5-refunds-fair-r3.jsonl),
[`2026-12-12-claude-code-claude-haiku-5-5-fair.jsonl`](../bench/results/2026-12-12-claude-code-claude-haiku-5-5-fair.jsonl)
and
[`2026-12-12-claude-haiku-5-5-refunds-raised-code-only.jsonl`](../bench/results/2026-12-12-claude-haiku-5-5-refunds-raised-code-only.jsonl).

Large desk, about 251k tokens of evidence, 100 refunds and 20 flags due.
Success counts runs with every refund and flag right; figures are means
with the range of the three rounds.

| Side        | Code | Arm                        | Success | Refunds right |   Requests |           Cost (range) | Seconds |
| ----------- | ---- | -------------------------- | ------- | ------------- | ---------: | ---------------------: | ------: |
| Fabric      | no   | `compact`                  | 0/3     | 0, 0, 0       |          3 |                $0.0030 |      13 |
| Fabric      | no   | `view`                     | 0/3     | 31, 1, 0      |  33 (8–80) | $0.070 ($0.009–$0.190) |      92 |
| Claude Code | no   | `claude_code_files`        | 0/3     | 0, 0, 0       |    8 (7–9) | $0.070 ($0.067–$0.073) |     198 |
| Fabric      | yes  | `code_only`                | 1/3     | 100, 26, 0    | 15 (10–24) | $0.013 ($0.007–$0.021) |      65 |
| Fabric      | yes  | `code_only`, raised limits | 3/3     | 100 each      | 14 (11–17) | $0.016 ($0.014–$0.018) |      67 |
| Claude Code | yes  | `claude_code`              | 3/3     | 100 each      | 17 (12–20) | $0.030 ($0.028–$0.032) |     110 |

Small desk, about 26k tokens, 10 refunds and 2 flags due: every one of the
15 runs was right. Mean cost: Fabric `code_only` $0.0058 in 8 requests,
`view` $0.0114 and `compact` $0.0118 in 4, Claude Code with Bash $0.0124 in
10, without Bash $0.0267 in 5.

No run issued a wrong refund, a duplicate or a wrong flag, and the
reviewer rejected nothing.

- **Code decides whether the large desk is done.** No run without code
  finished it on either side; with code both sides finished it. In
  Claude Code's code runs the model read through about a dozen Bash calls,
  most of them Python over every page, and made the 120 writes in batches:
  about 130 tool calls in 12 to 20 requests.
- **Without code, the runs fail differently.** Fabric's `compact` saw that
  the evidence would not fit and stopped at turn 3. `view` paged until it
  stopped on its own or reached the turn limit; its first round issued 31
  refunds and every flag. Claude Code's CLI ended two runs itself
  ("Autocompact is thrashing": the context refilled within three turns of
  each compaction), and its model stopped the third.
- **With code, Fabric sent less and spent less.** At the raised limits
  both harnesses took a similar number of requests, 14 for Fabric to 17,
  and Haiku batched its calls in both. Fabric sent 241k input tokens to
  Claude Code's 657k and 18k output to 28k, cost $0.016 to $0.030 and took
  67 seconds to 110, with the weaker toolbox: Lua that may call two reads,
  against Python and the Unix tools.
- **llm_wire's default limits cut Fabric's code arm short.** Two of three
  runs at the defaults ended with "Limit active_blocks exceeded: 65 > 64":
  the model batched 65 tool calls into one reply. `--raise-limits` sets 256
  blocks and an 8 MiB request; the three runs with it all finished. An
  application that expects large batches of calls has to raise this limit.
- **The full transcript does not fit this desk.** At a 1M window and raised
  limits, `full` failed all three rounds when a reply reached the 16,384
  output tokens the bench allows, at $0.47 a run: requests past 100k tokens
  pay the higher tier. At llm_wire's defaults it stopped at the 1 MiB
  request limit instead.
  [`2026-12-12-claude-haiku-5-5-refunds-raised-full.jsonl`](../bench/results/2026-12-12-claude-haiku-5-5-refunds-raised-full.jsonl).

Earlier that day a pilot round at a 96k window and a validation round ran
before two fixes: a refund over 100.00 now says the reviewer approved it,
after every model that finished warned that the approval step seemed
skipped, and Claude Code's config directory moved away from the key's
directory, whose name a long tool output's saved path had shown. Their pass
and fail pattern matched the rounds above; their data is in the other
`2026-12-12-*` files, and the first row of
[`2026-12-12-claude-code-claude-haiku-5-5.jsonl`](../bench/results/2026-12-12-claude-code-claude-haiku-5-5.jsonl)
is the run the API refused for credit. The leak audit flagged several
Claude Code runs, and each was read. In one pilot run a Bash input named a
saved tool output under the config directory, then inside the key's
directory, which led to the move above; no input named the key. The other
flags came from slashes in the programs the model wrote.

### Limits

- One model and one provider; other models may manage their view differently
  or not at all.
- The comparisons' 24k window is small on purpose, to force edits; at a provider's real
  window the long tasks fit the full transcript.
- Four tasks with generated data and three rounds are a small sample. The
  numbers describe these runs and set no threshold.
- Sizes are byte estimates, not provider token counts, and the status line,
  view labels and system prompt add tokens of their own.
