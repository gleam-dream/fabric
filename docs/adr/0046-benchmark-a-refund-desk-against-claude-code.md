# Benchmark a refund desk against Claude Code

<a id="adr-0046"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
Every task in the benchmark (ADR 0039) only reads: the model finds facts and
returns an answer, so an arm can only be wrong in its answer and the
measurements are about context and cost. Fabric exists for agents whose
actions have effects: typed tools, a policy gate, approval, and effects that
happen once across a lost runner. None of that is measured, and nothing
compares Fabric's arms with a general coding agent given the same work.

## Decision

- A new task, `refunds`, is a refund desk. Its evidence is a workspace of
  files: orders as JSON, payment exports as CSV, ledger pages and a refund
  policy. Reading is free; the writes are `issue_refund(order, amount)` and
  `flag_account(account, reason)`, tools the model alone may call in every
  arm. A refund over $100 needs approval.
- A seeded generator writes the workspace and its answer key at two sizes,
  `small` (60 orders, about 25k tokens of evidence) and `large` (600 orders,
  about 250k). About ten hand-written trap templates (a double charge, a
  refund already issued, a partial shipment, a currency mismatch, an open
  chargeback, a fraud signal to flag rather than refund, a near-duplicate
  that is not one, and others) are filled with generated ids, amounts and
  dates. The output is committed.
- An oracle reviewer decides every approval: it approves a refund whose order
  and amount are in the answer key, once per order, and rejects any other,
  a second refund of an order included; the model sees a rejection and may
  try again.
- A grader scores a run from its write log against the answer key: refunds
  applied correctly, wrong refunds applied (only one of $100 or less can pass
  the reviewer), refunds missed, rejected requests (the reviewer's load) and
  accounts flagged right and wrong. A run succeeds when it applied every
  expected refund, applied no wrong one and flagged exactly the expected
  accounts.
- Fabric's arms read the workspace through two tools, `list_files` and
  `read_file`: the full, compact and view arms as reads the model calls,
  the code arms from the sandbox's `lua` tool.
- A Claude Code session does the same task, headless (`claude -p`), in a copy
  of the workspace without the answer key, outside the repository. It reads
  with its own tools, Read and Glob kept to that copy, and writes through a
  small MCP server, built on Relay, that applies the same approval rule and
  the same reviewer and logs every call in the grader's format. Bash, where
  allowed, runs in the CLI's sandbox, which denies reads of the key's
  directory, the repository and the home directory. Its user settings,
  memory and other MCP servers are left out of the run. Its usage and cost
  come from its JSON output.
- Both sides run Claude Haiku 5.5. Haiku prices input at $0.10 per million
  tokens up to a 100k-token prompt and five times that above it, so the price
  table gains a tier, priced reply by reply, and every arm's window stays
  at 100k.
- The live plan is one round of every side at both sizes, then two more under
  one spend cap of $10 that counts Claude Code's reported cost with the
  bench's own. The bench refuses a model call once the cap is reached; a
  Claude Code session, whose cost is known only at its end, gets what the
  cap leaves as `--max-budget-usd`. One small-size run of each of the view
  and code arms is recorded and replayed in the gate, as for the other
  tasks; the full and compact arms are not recorded. Claude Code runs are
  live only: its requests change with the CLI's version and system prompt,
  so a recording would replay one version of the CLI.
- Exactly-once refunds across a lost runner are a scripted test in the gate,
  not a live run: the scripted model issues the expected refunds, the test
  stops the runner at each write in turn, once with the write reaching the
  ledger and once with it lost on the way. Recovery makes the running write
  an uncertain effect, the desk reconciles it from the ledger by its action
  reference, and the ledger holds each refund once and loses none.

Rejected: writes as lines a Claude Code session appends to a file, which drops
the approval rule from its side; the Claude Agent SDK in place of the CLI,
which measures a custom agent rather than a Claude Code session; approving
every request, which makes the approval step measure nothing; refusing every
request over $100, which turns the task into one of escalation; hand-written
evidence only, which rules out the large size; and a live crash run, whose
outcome changes with the model's path and spends credit on every rerun.

## Consequences

- The benchmark gains writes, a policy with approval, a grader that is not an
  answer check, and a second agent harness to compare with.
- The committed workspaces add about 1 MB. The gate replays only the small
  size; its runtime grows by the recovery test and three replays.
- The reviewer knows the answer key, so a wrong refund over $100 never
  reaches the ledger. Results report rejected requests beside wrong refunds,
  so the two are read together.
- A Claude Code comparison needs `claude` on the machine and depends on its
  version, its system prompt and its tools, which change without notice. Each
  result records the CLI version.
- Claude Code sends a large fixed prompt with every request. At the small size
  that overhead can dominate its cost; the large size is where the strategies
  differ.
- Generated evidence has a family resemblance a model may learn within one
  run; the trap templates vary their wording to resist that.

## Verification

- The generator is deterministic: one seed and size give the same workspace
  and answer key on every machine.
- Every trap template appears at both sizes, and the answer key has at least
  one refund over $100 and at least one account to flag.
- The grader scores the scripted model's write log as a success, and scores
  logs with one wrong, one missing or one duplicate refund as failures that
  name the case.
- The MCP server applies the same approval rule and reviewer as the Fabric
  policy, checked on the same requests.
- The recovery test passes when the runner is stopped at each write.
- The small-size cassettes of the view and code arms replay in the gate.
